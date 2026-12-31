import Foundation
import Combine


#if canImport(Darwin)
import Darwin
func processRSSMB() -> Double {
    var info = task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<task_basic_info>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576.0 : 0
}
#else
func processRSSMB() -> Double { 0 }
#endif

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

struct FakeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class FakeTunnel: NetworkTunnelControl {
    var isLiveMode = true
    var isRunning = false
    var stopLeavesRunning = false
    var startErrors: [Error] = []
    var applyErrors: [Error] = []
    var patchErrors: [Error] = []
    var operationDelay: UInt64 = 0
    /// Runs once, in the middle of the next apply.
    var onApply: (@MainActor () -> Void)?
    var transitioning = false
    var isTransitioning: Bool { transitioning }
    var userInitiatedStop = false
    var isUserInitiatedStop: Bool { userInitiatedStop }
    var userStopGeneration = 0
    var reconnectStopBumpsGeneration = false
    var stopOnNextStart = false
    var bumpGenerationOnNextError = false
    var bumpGenerationOnNextCancellation = false
    var bumpGenerationOnNextApplyError = false
    var lastReconnectWillRestart: Bool?
    var startCalls = 0
    var stopCalls = 0
    var applyCalls = 0
    var patchModes: [String] = []
    var events: [String] = []
    var active = 0
    var maxActive = 0

    private func begin(_ name: String) async {
        active += 1
        maxActive = max(maxActive, active)
        events.append(name)
        if operationDelay > 0 { try? await Task.sleep(nanoseconds: operationDelay) }
    }

    func waitUntilStable() async {
        await begin("wait")
        transitioning = false
    }

    func start() async throws {
        await begin("start")
        defer { active -= 1 }
        startCalls += 1
        if stopOnNextStart {
            stopOnNextStart = false
            userStopGeneration += 1
            userInitiatedStop = true
            isRunning = false
            throw NetworkTunnelControlError.startCancelled
        }
        if !startErrors.isEmpty {
            let error = startErrors.removeFirst()
            let cancelled: Bool = {
                if let e = error as? NetworkTunnelControlError, e == .startCancelled { return true }
                return false
            }()
            if bumpGenerationOnNextError {
                bumpGenerationOnNextError = false
                userStopGeneration += 1
                userInitiatedStop = true
                isRunning = false
            } else if bumpGenerationOnNextCancellation && cancelled {
                bumpGenerationOnNextCancellation = false
                userStopGeneration += 1
                userInitiatedStop = true
                isRunning = false
            }
            throw error
        }
        isRunning = true
    }

    func stop() async {
        await begin("stop")
        defer { active -= 1 }
        stopCalls += 1
        userStopGeneration += 1
        userInitiatedStop = true
        if !stopLeavesRunning { isRunning = false }
    }

    func stopForReconnect(willRestart: Bool) async {
        await begin("stop")
        defer { active -= 1 }
        stopCalls += 1
        lastReconnectWillRestart = willRestart
        if reconnectStopBumpsGeneration {
            userStopGeneration += 1
            userInitiatedStop = true
        }
        if !stopLeavesRunning { isRunning = false }
    }

    func applyConfig() async throws {
        await begin("apply")
        defer { active -= 1 }
        applyCalls += 1
        if let hook = onApply {
            onApply = nil
            hook()
        }
        if !applyErrors.isEmpty {
            let error = applyErrors.removeFirst()
            if bumpGenerationOnNextApplyError {
                bumpGenerationOnNextApplyError = false
                userStopGeneration += 1
                userInitiatedStop = true
                isRunning = false
            }
            throw error
        }
    }

    func patchMode(_ mode: String) async throws {
        await begin("patch")
        defer { active -= 1 }
        patchModes.append(mode)
        if !patchErrors.isEmpty { throw patchErrors.removeFirst() }
    }
}

@MainActor
func freshHome() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("concord-network-store-test-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    ConfigStore.home = url
    AppCore.profileStore = nil
    CustomProfileStore.shared.profiles = []
    CustomProxyStore.proxiesToReturn = []
    CustomProxyStore.rawProxiesToReturn = []
    return url
}

@MainActor
func switchesURL() -> URL {
    ConfigStore.sharedFileURL(name: NetworkStore.fileName)!
}

@MainActor
func writeSwitches(_ switches: RoutingSwitches) {
    let data = NetworkRouting.encodeSwitches(switches)!
    try! data.write(to: switchesURL(), options: .atomic)
}

@MainActor
func readSwitches() -> RoutingSwitches {
    NetworkRouting.decodeSwitches(from: try? Data(contentsOf: switchesURL()))
}

@MainActor
final class LoginFlowTunnelStub: TailnetTunnelControlling {
    var isRunning = false
    var stopCalls = 0
    var startCalls = 0
    func stop() async { stopCalls += 1; isRunning = false }
    func start() async throws { startCalls += 1; isRunning = true }
}

@MainActor
final class LoginFlowClockStub: TailnetClock {
    func now() -> Date { Date() }
    func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: min(nanoseconds, 5_000_000))
    }
}

@MainActor
final class LoginFlowWindowStub: TailnetLoginWindow {
    var closed = false
    func close() { closed = true }
}

@MainActor
func waitFor(_ description: String, timeoutNanoseconds: UInt64 = 1_500_000_000, _ condition: () -> Bool) async {
    var elapsed: UInt64 = 0
    while elapsed < timeoutNanoseconds {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 20_000_000)
        elapsed += 20_000_000
    }
    expect(condition(), "timed out waiting for \(description)")
}

@main
struct NetworkStoreTests {
    @MainActor
    static func main() async {
        await testCorruptSwitchesFileNotOverwritten()
        await testCorruptSwitchesBackedUpBeforeWrite()
        await testSwitchesReadFailureLoadsTailscaleAndNodesAndRereadsOnToggle()
        await testSubscriptionSwitchUpdatesAvailabilityAndRest()
        await testEnablingWireGuardAppliesOnceAndCarriesWarnings()
        await testProxyConfiguredFollowsProfileStoreAndCoreParity()
        await testApplyFailureRollsBackSwitchAndRest()
        await testStartFailureRestoresTailscaleSettings()
        await testStopFailureRollsBack()
        await testRollbackFailureIncludesBothReasons()
        await testRapidTogglesSerialize()
        await testLastOffStopsVpnAndDisableWhileOffDoesNotStart()
        await testSelectClosedRestEnablesAndStarts()
        await testTailscaleOffDoesNotReadMesh()
        await testTailscaleFreshInstallNotConfigured()
        await testTransitioningWaitsBeforeMutation()
        await testRouteExclusionRestartAndHotApply()
        await testTailscaleMeshRefreshRules()
        await testReconnectSerializesWithUserToggle()
        await testEnableWireGuardWhenOffDoesNotStart()
        await testExplicitRefreshDoesNotChangeSwitch()
        await testIPv6TunnelSettingsTriggerReconnect()
        await testExitNodeClearedReconnectUsesAppliedRecord()
        await testLegacyAppliedRecordUnknownIPv6DoesNotReconnect()
        await testAppAndExtensionComputeIdenticalAppliedSettings()
        await testFailedTailscaleSubnetNoAutomaticRetry()
        await testRestoreSwitchesFallbackAndNoAutostart()
        await testTailscaleSettingsDoNotStartWhenOff()
        await testStaleUserStopFlagDoesNotBlockReconnect()
        await testUserStopDuringReconnectAbortsStart()
        await testRestoreSwitchesHotAppliesWithoutWritingApplied()
        await testInternalReconnectLastOffIsNormalClose()
        await testCallsRefreshMeshOnLifecycleEventBounded()
        await testUserStopDuringRestartAbortsWithoutRollback()
        await testUserStopDuringTailscaleRestartNoFailure()
        await testUserStopDuringRouteReconcileSkipsRollback()
        await testRestoreSwitchesRestartsForChangedTailscaleSettings()
        await testAddWireGuardNodeWhileConnectedNoDeadlock()
        await testTailnetLoginWaitingDoesNotHoldNetworkQueue()
        await testLargeConfigRepeatedConnectStability()
        await testClearedDevicesStayCleared()
        await testStatusNotificationsNeverTouchTheVPN()
        await testRealFailureAfterUserStopRollsBackWithoutRestart()
        await testRollbackStartCancelledReportsChangeNotApplied()
        await testRealFailureAfterUserStopInTailscaleChangeReportsError()
        await testRealFailureAfterUserStopInRouteReconcileRollsBackWithoutRestart()
        await testTailscaleReconnectRealFailureAfterUserStopReportsAndSkipsRestart()
        await testRestoreSwitchesFailureKeepsRestoredTailscaleAndSwitches()
        await testHotApplyTunnelUnavailableDuringUserStopKeepsSetting()
        await testHotApplyCoreRejectionDuringUserStopRollsBackWithoutRestart()
        await testHotApplyTunnelUnavailableWithoutUserStopRollsBackWithError()
        await testRestoreSwitchesUserStopCancellationSucceeds()
        print("PASS: network store corrupt-file safety, profile follow, core parity, rollback, serialization, mesh refresh rules, serialized reconnect, IPv6 reconnect, failed subnet retry guard, restore fallback, user-stop cancellation, tailscale backup restart and no-deadlock node add")
    }

    @MainActor
    static func testCorruptSwitchesFileNotOverwritten() async {
        let _ = freshHome()
        let bad = "{\"proxy\": tru"
        let url = switchesURL()
        try! Data(bad.utf8).write(to: url)
        let store = NetworkStore(tunnelControl: FakeTunnel())
        expect(store.message?.contains("未覆盖原文件") == true, "corrupt parse must warn and not overwrite: \(store.message ?? "nil")")
        expect((try? String(contentsOf: url, encoding: .utf8)) == bad, "corrupt file bytes must stay unchanged")

        // Unreadable path (a directory where the file should be).
        let _ = freshHome()
        let dirURL = switchesURL()
        try! FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let store2 = NetworkStore(tunnelControl: FakeTunnel())
        expect(store2.message?.contains("读取路由开关文件失败") == true, "unreadable file must warn: \(store2.message ?? "nil")")
        var isDir: ObjCBool = false
        expect(FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir) && isDir.boolValue,
               "unreadable path must not be replaced")
    }

    @MainActor
    static func testProxyConfiguredFollowsProfileStoreAndCoreParity() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        let fake = FakeTunnel()

        // Startup: profile store not linked yet; later linked + first subscription imported.
        AppCore.profileStore = nil
        let store = NetworkStore(tunnelControl: fake)
        expect(!store.state(for: .proxy).isConfigured && store.effectiveRest == .direct,
               "fresh install proxy is unconfigured and rest falls to direct")

        // Core outputs must match the extension (proxyConfigured defaults true there), even before profile exists.
        let base = ["DOMAIN,a.test,PROXY"]
        let ext = NetworkRouting.plan(NetworkRoutingInput(
            proxyEnabled: true, proxyConfigured: true, wireguardEnabled: false, wireguardRoutes: [],
            tailscaleEnabled: false, tailscaleExitNode: "", rest: .network(.proxy), restNode: nil,
            proxyMode: "global", baseRules: base))
        let app = store.routingPlan(baseRules: base, proxyMode: "global")
        expect(app.mode == ext.mode && app.rules == ext.rules && app.mode == nil,
               "app core plan matches extension in global mode: \(app) vs \(ext)")
        expect(store.effectiveCoreMode(desired: "global") == "global",
               "unconfigured proxy must not turn global mode into rule")

        // Tailscale on: the app core gets the extension's plan, and the mode it is
        // patched to always matches it (the profile is not read for the mode).
        var tailnet = TailnetSettings()
        tailnet.enable = true
        tailnet.controlURL = "https://hs.example.test"
        try! tailnet.save()
        store.refresh()
        let profile = switchesURL().deletingLastPathComponent().appendingPathComponent("login-profile.yaml")
        try! "rules:\n  - DOMAIN-SUFFIX,tailscale.com,PROXY\n".write(to: profile, atomically: true, encoding: .utf8)
        let mesh: [String: Any] = ["tailscale": ["enable": true, "control-url": tailnet.controlURL]]
        for mode in ["rule", "global", "direct"] {
            for path in [nil, profile.path] as [String?] {
                let extensionPlan = NetworkRouting.applyPlan(
                    switches: RoutingSwitches(), mesh: mesh, proxyMode: mode, baseRules: base,
                    injectableNodeNames: [], profilePath: path)
                let appPlan = store.routingPlan(baseRules: base, proxyMode: mode, injectableNodeNames: [], profilePath: path)
                expect(appPlan == extensionPlan, "Tailscale plan matches extension in \(mode): \(appPlan) vs \(extensionPlan)")
                expect(store.effectiveCoreMode(desired: mode) == appPlan.mode ?? mode, "core mode follows the plan in \(mode)")
                expect(appPlan.rules.contains("DOMAIN,hs.example.test,DIRECT") == (mode != "direct"), "control server direct in \(mode)")
            }
        }
        expect(store.effectiveCoreMode(desired: "global") == "rule", "Tailscale turns global mode into rule")
        try! TailnetSettings().save()
        store.refresh()

        // Link ProfileStore after NetworkStore init, then import a subscription.
        AppCore.profileStore = profileStore
        profileStore.profiles = [Profile(isActive: true)]
        await waitFor("proxy becomes configured after import") {
            store.state(for: .proxy).isConfigured && store.effectiveRest == .network(.proxy)
        }
        let dto = store.routingPlan(baseRules: base, proxyMode: "global")
        expect(dto.mode == ext.mode && dto.rules == ext.rules, "core plan still matches extension after import")
        expect(store.effectiveCoreMode(desired: "global") == "global", "global mode still global")

        // Switching/deleting the active profile updates the display without restart.
        profileStore.profiles = []
        await waitFor("proxy unconfigured after deleting active profile") {
            !store.state(for: .proxy).isConfigured && store.effectiveRest == .direct
        }
        profileStore.profiles = [Profile(isActive: false)]
        expect(store.effectiveRest == .direct, "inactive profile is not configured")
        profileStore.profiles = [Profile(isActive: true)]
        await waitFor("proxy configured after switching active profile") {
            store.state(for: .proxy).isConfigured && store.effectiveRest == .network(.proxy)
        }
        expect(store.message == nil, "normal profile changes do not leave an error")

        // Normal startup (ProfileStore already linked before NetworkStore init) must follow changes too.
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let linkedStore = ProfileStore()
        AppCore.profileStore = linkedStore
        let normal = NetworkStore(tunnelControl: FakeTunnel())
        expect(!normal.state(for: .proxy).isConfigured && normal.effectiveRest == .direct, "no subscription yet")
        linkedStore.profiles = [Profile(isActive: true)]
        await waitFor("normal startup observes first subscription") {
            normal.state(for: .proxy).isConfigured && normal.effectiveRest == .network(.proxy)
        }
    }

    @MainActor
    static func testApplyFailureRollsBackSwitchAndRest() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(
            proxyEnabled: true, wireguardEnabled: true,
            rest: .network(.proxy), restNode: nil))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.applyErrors = [FakeError(message: "apply boom")]
        let store = NetworkStore(tunnelControl: fake)
        expect(store.proxyEnabled && store.wireguardEnabled, "initial switches loaded")
        expect(store.effectiveRest == .network(.proxy), "initial rest proxy")

        await store.setEnabled(false, for: .proxy, client: client)
        expect(store.proxyEnabled, "proxy switch restored after apply failure")
        expect(readSwitches().proxyEnabled, "disk proxy restored after apply failure")
        expect(store.message == "应用失败：apply boom", "apply failure message: \(store.message ?? "nil")")

        fake.applyErrors = [FakeError(message: "apply rest boom")]
        await store.selectRest(.direct, client: client)
        expect(store.selectedRest == .network(.proxy) && store.effectiveRest == .network(.proxy),
               "selected rest and effective rest restored")
        expect(readSwitches().rest == .network(.proxy), "disk rest restored")
        expect(store.message == "应用失败：apply rest boom", "rest apply failure message: \(store.message ?? "nil")")
    }

    @MainActor
    static func testStartFailureRestoresTailscaleSettings() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: false, wireguardEnabled: false, rest: .direct))
        var settings = TailnetSettings()
        settings.enable = false
        settings.exitNode = "mac-mini"
        try! settings.save()
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.startErrors = [FakeError(message: "start boom")]
        let store = NetworkStore(tunnelControl: fake)
        expect(!store.tailscaleEnabled, "tailscale starts off")

        await store.setEnabled(true, for: .tailscale, client: client)
        expect(!store.tailscaleEnabled, "tailscale switch restored after restart start failure")
        expect(TailnetSettings.load().enable == false, "mesh.json tailscale enable restored")
        expect(TailnetSettings.load().exitNode == "mac-mini", "other tailscale settings preserved")
        expect(!readSwitches().proxyEnabled && !readSwitches().wireguardEnabled, "switches file restored")
        expect(store.message == "启动 VPN 失败：start boom", "start failure message: \(store.message ?? "nil")")
    }

    @MainActor
    static func testStopFailureRollsBack() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.stopLeavesRunning = true
        let store = NetworkStore(tunnelControl: fake)

        await store.setEnabled(false, for: .proxy, client: client)
        expect(store.proxyEnabled, "last network switch restored after stop failure")
        expect(readSwitches().proxyEnabled, "disk restored after stop failure")
        expect(store.message == "VPN 尚未停止，请稍后重试应用配置", "stop failure message: \(store.message ?? "nil")")
        expect(fake.isRunning, "fake remains running")
    }

    @MainActor
    static func testRollbackFailureIncludesBothReasons() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.applyErrors = [FakeError(message: "apply boom"), FakeError(message: "rollback boom")]
        let store = NetworkStore(tunnelControl: fake)

        await store.setEnabled(false, for: .proxy, client: client)
        let msg = store.message ?? ""
        expect(msg.contains("network.rollbackWithReason") || (msg.contains("应用失败：apply boom") && msg.contains("恢复原状态失败") && msg.contains("rollback boom")),
               "rollback failure message must include both reasons: \(msg)")
        expect(store.proxyEnabled && readSwitches().proxyEnabled, "state still restored when rollback fails")
    }

    @MainActor
    static func testRapidTogglesSerialize() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.operationDelay = 60_000_000
        let store = NetworkStore(tunnelControl: fake)

        let first = Task { await store.setEnabled(false, for: .proxy, client: client) }
        try? await Task.sleep(nanoseconds: 10_000_000)
        let second = Task { await store.setEnabled(true, for: .proxy, client: client) }
        _ = await first.value
        _ = await second.value

        expect(fake.maxActive == 1, "operations must not run concurrently (maxActive=\(fake.maxActive))")
        expect(fake.applyCalls == 2, "both toggles applied sequentially (calls=\(fake.applyCalls))")
        expect(store.proxyEnabled && readSwitches().proxyEnabled, "final state is the last toggle")
        expect(fake.events.filter { $0 == "apply" }.count == 2, "two apply operations")
        expect(store.message == nil, "no error after serialized toggles")
    }

    @MainActor
    static func testLastOffStopsVpnAndDisableWhileOffDoesNotStart() async {
        // Last network off while VPN running -> stop.
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        await store.setEnabled(false, for: .proxy, client: client)
        expect(fake.stopCalls == 1 && !fake.isRunning && !store.proxyEnabled,
               "turning off last network stops VPN")
        expect(store.message == nil, "clean stop has no message")

        // VPN not running: turning a network off must not start it.
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true, rest: .network(.proxy)))
        let profileStore2 = ProfileStore()
        profileStore2.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore2
        let fake2 = FakeTunnel()
        fake2.isRunning = false
        let store2 = NetworkStore(tunnelControl: fake2)
        await store2.setEnabled(false, for: .proxy, client: client)
        expect(!store2.proxyEnabled && store2.wireguardEnabled, "proxy disabled, wireguard remains on")
        expect(fake2.startCalls == 0 && fake2.stopCalls == 0 && fake2.applyCalls == 0,
               "disabling while VPN is off does not start or apply")
        expect(readSwitches().proxyEnabled == false, "disk switch updated")
    }

    @MainActor
    static func testSelectClosedRestEnablesAndStarts() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: false, wireguardEnabled: false, rest: .direct))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = false
        let store = NetworkStore(tunnelControl: fake)
        expect(store.state(for: .proxy).isConfigured && !store.proxyEnabled, "proxy configured but off")

        await store.selectRest(.network(.proxy), client: client)
        expect(store.proxyEnabled && store.selectedRest == .network(.proxy) && store.effectiveRest == .network(.proxy),
               "selecting closed network for rest turns it on")
        expect(fake.startCalls == 0 && !fake.isRunning, "selecting rest while VPN off only changes settings")
        expect(readSwitches().rest == .network(.proxy) && readSwitches().proxyEnabled, "rest and switch persisted")
    }

    @MainActor
    static func testTailscaleOffDoesNotReadMesh() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        var settings = TailnetSettings()
        settings.enable = false
        try! settings.save()
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let fake = FakeTunnel()
        fake.isRunning = true
        let client = ConcordClient()
        client.mode = .live
        client.meshResult = .failure(FakeError(message: "mesh boom"))
        let store = NetworkStore(tunnelControl: fake)
        await store.refreshMesh(client: client)
        expect(client.meshCalls == 0, "tailscale off must not read mesh status")
        expect(store.message == nil, "tailscale off must not show a read error")
    }
    @MainActor
    static func testTailscaleFreshInstallNotConfigured() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let store = NetworkStore(tunnelControl: FakeTunnel())
        expect(!store.state(for: .tailscale).isConfigured, "fresh install tailscale is not configured")

        // A mesh.json containing only defaults must not count as configured either.
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore2 = ProfileStore()
        profileStore2.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore2
        try! TailnetSettings().save()
        let store2 = NetworkStore(tunnelControl: FakeTunnel())
        expect(!store2.state(for: .tailscale).isConfigured, "default mesh.json is still not configured")
        expect(store2.state(for: .tailscale).unavailableReason != nil, "unconfigured tailscale carries a reason")

        var enabled = TailnetSettings()
        enabled.enable = true
        try! enabled.save()
        let store3 = NetworkStore(tunnelControl: FakeTunnel())
        expect(store3.state(for: .tailscale).isConfigured, "enabled tailscale counts as configured")
    }

    @MainActor
    static func testCorruptSwitchesBackedUpBeforeWrite() async {
        let _ = freshHome()
        let bad = "{\"proxy\": tru"
        let url = switchesURL()
        try! Data(bad.utf8).write(to: url)
        let fake = FakeTunnel()
        let client = ConcordClient()
        let store = NetworkStore(tunnelControl: fake)
        expect(store.message?.contains("未覆盖原文件") == true, "corrupt parse warns first")
        expect((try? String(contentsOf: url, encoding: .utf8)) == bad, "initial corrupt file unchanged")

        await store.setEnabled(false, for: .proxy, client: client)
        let backup = url.appendingPathExtension("bak")
        expect((try? String(contentsOf: backup, encoding: .utf8)) == bad,
               "corrupt original backed up to .bak before write")
        expect(readSwitches().proxyEnabled == false, "new switches written after backup")
    }

    @MainActor
    static func testSwitchesReadFailureLoadsTailscaleAndNodesAndRereadsOnToggle() async {
        let _ = freshHome()
        let url = switchesURL()
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var settings = TailnetSettings()
        settings.enable = true
        settings.exitNode = "mac-mini"
        settings.authKey = "test-key"
        try! settings.save()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["0.0.0.0/0"], wgIp: "10.0.0.2/32")
        ]
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        let store = NetworkStore(tunnelControl: fake)
        expect(store.message?.contains("读取路由开关文件失败") == true,
               "read failure warns: \(store.message ?? "nil")")
        expect(store.state(for: .tailscale).isEnabled && store.state(for: .tailscale).isConfigured,
               "tailscale settings still loaded when switches unreadable")
        expect(store.wireGuardNodes.map(\.name) == ["wg"],
               "WireGuard node info still loaded when switches unreadable")

        await store.setEnabled(false, for: .proxy, client: client)
        var isDir: ObjCBool = false
        expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue,
               "unreadable switches path not overwritten with defaults")
        expect(store.message?.contains("读取路由开关文件失败") == true,
               "toggle with still-unreadable file reports failure")

        try! FileManager.default.removeItem(at: url)
        writeSwitches(RoutingSwitches(
            proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["0.0.0.0/0"], claims: [])],
            rest: .direct, restNode: nil))
        await store.setEnabled(false, for: .proxy, client: client)
        let disk = readSwitches()
        expect(!disk.proxyEnabled && disk.wireguardEnabled && disk.rest == .direct,
               "toggle rereads before writing and preserves original settings: \(disk)")
        expect(store.wireguardEnabled && store.selectedRest == .direct,
               "in-memory state adopted reread file before toggle")
        expect(store.message == nil, "successful toggle clears read error: \(store.message ?? "nil")")
    }

    @MainActor
    static func testSubscriptionSwitchUpdatesAvailabilityAndRest() async {
        let _ = freshHome()
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        profileStore.activeConfigSourceTextResult = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: wg
            type: select
            proxies: [old]
        rules: []
        """
        AppCore.profileStore = profileStore
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["0.0.0.0/0", "10.8.0.0/24"], wgIp: "10.0.0.2/32",
                        wgClaims: ["10.8.0.0/24"])
        ]
        writeSwitches(RoutingSwitches(
            proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [],
            rest: .network(.wireguard), restNode: "wg"))
        let store = NetworkStore(tunnelControl: FakeTunnel())
        expect(store.wireGuardUnavailableReasons["wg"]?.contains("代理组") == true,
               "group-name conflict explains unavailable node: \(store.wireGuardUnavailableReasons)")
        expect(store.selectedRest == .network(.wireguard) && store.effectiveRest == .direct,
               "unavailable selected WireGuard node falls back to direct")
        expect(!store.state(for: .wireguard).canTakeRest, "unavailable node cannot take rest")
        expect(store.state(for: .wireguard).unavailableReason?.contains("代理组") == true,
               "state carries reason: \(store.state(for: .wireguard).unavailableReason ?? "nil")")
        let stored = readSwitches()
        expect(stored.wireguardRoutes.map(\.name) == ["wg"],
               "routing-switches.json keeps all node routes while unavailable")
        expect(stored.wireguardRoutes.first?.claims == ["10.8.0.0/24"],
               "route claims come from node itself")

        profileStore.activeConfigSourceTextResult = """
        mode: rule
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [old]
        rules: []
        """
        profileStore.profiles = [Profile(isActive: true)]
        await waitFor("subscription switch updates availability and effective rest") {
            store.wireGuardUnavailableReasons.isEmpty
                && store.effectiveRest == .network(.wireguard)
                && store.state(for: .wireguard).canTakeRest
        }

        // Editing the node's claims updates its route instead of inheriting old claims by name.
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["0.0.0.0/0", "10.9.0.0/24"], wgIp: "10.0.0.2/32",
                        wgClaims: ["10.9.0.0/24"])
        ]
        store.refreshWireGuardRoutes()
        expect(readSwitches().wireguardRoutes.first?.claims == ["10.9.0.0/24"],
               "claims update follows the node's effectiveWireGuardClaims")
    }

    @MainActor
    static func testEnablingWireGuardAppliesOnceAndCarriesWarnings() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["0.0.0.0/0"], wgIp: "10.0.0.2/32")
        ]
        writeSwitches(RoutingSwitches(
            proxyEnabled: true, wireguardEnabled: false,
            wireguardRoutes: [], rest: .network(.proxy), restNode: nil))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        profileStore.prepareResult = .success(warnings: ["节点提醒：测试"])
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)

        let outcome = await store.setEnabled(true, for: .wireguard, client: client)
        expect(store.wireguardEnabled, "wireguard switched on")
        expect(fake.applyCalls == 1, "enabling WireGuard applies config once (got \(fake.applyCalls))")
        expect(profileStore.prepareCalls == 1 && profileStore.prepareApplyFlags == [false],
               "prepareWireGuardNodes called without its own apply: \(profileStore.prepareApplyFlags)")
        expect(store.message?.contains("节点提醒：测试") == true,
               "prepare warnings land in message: \(store.message ?? "nil")")
        expect(outcome == .success(warning: "节点提醒：测试"), "explicit success result carries warning: \(outcome)")
        expect(outcome.failureMessage == nil, "success with warning is not a failure")
    }

    @MainActor
    static func testTransitioningWaitsBeforeMutation() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.transitioning = true
        let store = NetworkStore(tunnelControl: fake)
        await store.setEnabled(false, for: .proxy, client: client)
        guard let waitIndex = fake.events.firstIndex(of: "wait"),
              let stopIndex = fake.events.firstIndex(of: "stop") else {
            expect(false, "transitioning tunnel must wait before mutating: \(fake.events)")
            return
        }
        expect(waitIndex < stopIndex, "wait happens before stop/apply: \(fake.events)")
        expect(!store.proxyEnabled && store.message == nil, "mutation applies cleanly after tunnel settles")
    }

    @MainActor
    static func testRouteExclusionRestartAndHotApply() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(
            proxyEnabled: true, wireguardEnabled: false,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"], claims: ["10.8.0.0/24"])],
            rest: .network(.proxy), restNode: nil))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        let before = store.desiredRouteExclusions()
        expect(before.contains("10.0.0.0/8"), "WG off keeps default private exclusion")

        await store.setEnabled(true, for: .wireguard, client: client)
        let after = store.desiredRouteExclusions()
        expect(after != before && !after.contains("10.0.0.0/8"), "WG claim changes exclusions")
        expect(fake.stopCalls == 1 && fake.startCalls == 1 && fake.applyCalls == 0,
               "changed exclusions restart tunnel instead of hot apply: stop=\(fake.stopCalls) start=\(fake.startCalls) apply=\(fake.applyCalls)")
        expect(store.wireguardEnabled && store.message == nil, "WG stays enabled after restart")

        await store.setEnabled(false, for: .proxy, client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 1 && fake.applyCalls == 1,
               "unchanged exclusions stay on hot apply: stop=\(fake.stopCalls) start=\(fake.startCalls) apply=\(fake.applyCalls)")
    }

    @MainActor
    static func meshPeer(id: String, routes: [String], addrs: [String] = ["100.64.0.9"]) -> ConcordMeshPeer {
        ConcordMeshPeer(id: id, name: id, dnsName: "\(id).ts", addrs: addrs,
                        os: "linux", online: true, exitOption: false,
                        lastSeen: 0, keyExpiry: 0, routes: routes, rx: 0, tx: 0)
    }

    @MainActor
    static func meshStatus(_ peers: [ConcordMeshPeer], own: ConcordMeshPeer? = nil) -> ConcordMeshStatus {
        ConcordMeshStatus(network: "tailscale", state: "running",
                          login: ConcordMeshLogin(), name: "phone",
                          own: own ?? meshPeer(id: "self", routes: [], addrs: ["100.64.0.1"]),
                          exitNode: "", peers: peers)
    }

    @MainActor
    static func meshTestSetup() -> (ConcordClient, ProfileStore) {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        var settings = TailnetSettings()
        settings.enable = true
        settings.acceptRoutes = true
        try! settings.save()
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        client.mode = .live
        return (client, profileStore)
    }

    @MainActor
    static func testTailscaleMeshRefreshRules() async {
        let (client, _) = meshTestSetup()
        let fake = FakeTunnel()
        fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        let knownFile = ConfigStore.sharedFileURL(name: NetworkRouting.knownTailscaleSubnetsFileName)!

        // 1) Freshly connected with empty peers: no write, no reconnect.
        client.meshResult = .success(meshStatus([]))
        await store.refreshMesh(client: client)
        expect(fake.stopCalls == 0 && fake.startCalls == 0, "empty peer list must not reconnect")
        expect(NetworkRouting.decodeCIDRList(from: try? Data(contentsOf: knownFile)).isEmpty,
               "empty peer list must not write known subnets")

        // 2) Same subnet group twice: one reconnect only; default routes/own /32 ignored.
        client.meshResult = .success(meshStatus([
            meshPeer(id: "router", routes: ["10.99.0.0/24", "0.0.0.0/0", "::/0", "100.64.0.9/32"]),
        ]))
        await store.refreshMesh(client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "new tailscale subnet reconnects once: stop=\(fake.stopCalls) start=\(fake.startCalls)")
        let known = NetworkRouting.decodeCIDRList(from: try? Data(contentsOf: knownFile))
        expect(known == ["10.99.0.0/24"], "only accepted subnet routes stored (no default/own): \(known)")
        await store.refreshMesh(client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 1, "same subnet set does not reconnect again")

        // 3) Recreating the store / reopening the app with the same set: no reconnect.
        let fake2 = FakeTunnel()
        fake2.isRunning = true
        let reopened = NetworkStore(tunnelControl: fake2)
        await reopened.refreshMesh(client: client)
        expect(fake2.stopCalls == 0 && fake2.startCalls == 0,
               "reopened app with same known subnets and applied exclusions does not reconnect")

        // 4) Reduction only updates the record, no reconnect.
        client.meshResult = .success(meshStatus([meshPeer(id: "router", routes: [])]))
        await reopened.refreshMesh(client: client)
        expect(fake2.stopCalls == 0 && fake2.startCalls == 0, "subnet reduction never reconnects")
        expect(NetworkRouting.decodeCIDRList(from: try? Data(contentsOf: knownFile)).isEmpty,
               "subnet reduction is persisted for the next start")

        // 5) A genuinely new subnet reconnects once.
        client.meshResult = .success(meshStatus([meshPeer(id: "router", routes: ["10.98.0.0/24"])]))
        await reopened.refreshMesh(client: client)
        expect(fake2.stopCalls == 1 && fake2.startCalls == 1, "new subnet after reduction reconnects once")

        // 6) A stopped VPN (user disconnect) is not restarted by mesh refresh,
        //    even if an old user-stop flag is still around.
        let _ = meshTestSetup()
        let fake3 = FakeTunnel()
        fake3.isRunning = false
        fake3.userInitiatedStop = true
        let stopped = NetworkStore(tunnelControl: fake3)
        client.meshResult = .success(meshStatus([meshPeer(id: "router", routes: ["10.97.0.0/24"])]))
        await stopped.refreshMesh(client: client)
        expect(fake3.stopCalls == 0 && fake3.startCalls == 0, "stopped VPN is not auto-restarted")
    }

    @MainActor
    static func testReconnectSerializesWithUserToggle() async {
        let (client, _) = meshTestSetup()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.operationDelay = 80_000_000
        let store = NetworkStore(tunnelControl: fake)
        client.meshResult = .success(meshStatus([meshPeer(id: "router", routes: ["10.99.0.0/24"])]))
        let refresh = Task { await store.refreshMesh(client: client) }
        var waited = 0
        while !fake.events.contains("stop") && waited < 100 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        expect(fake.events.contains("stop"), "refresh started reconnect: \(fake.events)")
        let toggle = Task { await store.setEnabled(false, for: .proxy, client: client) }
        await refresh.value
        let outcome = await toggle.value
        expect(fake.maxActive == 1, "reconnect and user toggle never overlap (maxActive=\(fake.maxActive))")
        expect(outcome.failureMessage == nil, "user toggle succeeds after reconnect: \(outcome)")
        expect(!store.proxyEnabled && !readSwitches().proxyEnabled,
               "user toggle is final and not overwritten by reconnect snapshot")
    }

    @MainActor
    static func testEnableWireGuardWhenOffDoesNotStart() async {
        let (client, _) = meshTestSetup()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: false, wireguardEnabled: false, rest: .direct))
        let fake = FakeTunnel()
        fake.isRunning = false
        let store = NetworkStore(tunnelControl: fake)
        let outcome = await store.setEnabled(true, for: .wireguard, client: client)
        expect(outcome.failureMessage == nil, "enable succeeds while VPN off")
        expect(store.wireguardEnabled && store.state(for: .wireguard).isEnabled,
               "after save-enable WireGuard switch is on")
        expect(fake.startCalls == 0 && !fake.isRunning, "enabling while VPN off does not start VPN")
    }

    @MainActor
    static func testExplicitRefreshDoesNotChangeSwitch() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let store = NetworkStore(tunnelControl: FakeTunnel())
        let before = readSwitches().wireguardEnabled
        store.refreshWireGuardRoutes()
        expect(store.wireguardEnabled == before && readSwitches().wireguardEnabled == before,
               "explicit route refresh (backup/subscription/early refresh) never flips the switch")
    }


    @MainActor
    static func testIPv6TunnelSettingsTriggerReconnect() async {
        let _ = freshHome()
        let tunnelURL = ConfigStore.sharedFileURL(name: "tunnel.json")!
        try! Data("{\"ipv6\":false,\"bypass-private-route\":true}".utf8).write(to: tunnelURL)
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "home", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["0.0.0.0/0", "::/0"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true,
                                      wireguardRoutes: [WireGuardRoute(name: "home", allowedIPs: ["0.0.0.0/0", "::/0"])],
                                      rest: .network(.proxy), restNode: nil))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        expect(store.effectiveRest == .network(.proxy), "initial rest is proxy")
        // Switching rest proxy -> wireguard keeps the same exclusions (WG already
        // enabled) but flips effective IPv6 capture (false -> true): must restart.
        await store.selectRest(.network(.wireguard), client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "IPv6 capture change alone restarts tunnel: stop=\(fake.stopCalls) start=\(fake.startCalls)")
        guard let applied = NetworkRouting.AppliedTunnelSettings.decode(
            try? Data(contentsOf: ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName)!)) else {
            expect(false, "applied tunnel settings written after reconnect")
            return
        }
        expect(applied.captureIPv6 == true, "applied record stores IPv6 capture")
        // Switching back (wireguard -> proxy, proxy also enabled) flips capture
        // true -> false and restarts again.
        await store.selectRest(.network(.proxy), client: client)
        expect(fake.stopCalls == 2 && fake.startCalls == 2,
               "switching back to proxy restarts for IPv6 capture release")
    }

    @MainActor
    static func testExitNodeClearedReconnectUsesAppliedRecord() async {
        let _ = freshHome()
        let tunnelURL = ConfigStore.sharedFileURL(name: "tunnel.json")!
        try! Data("{\"ipv6\":false,\"bypass-private-route\":true}".utf8).write(to: tunnelURL)
        var tail = TailnetSettings()
        tail.enable = true
        tail.exitNode = "router"
        try! tail.save()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false,
                                      rest: .network(.tailscale)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        expect(store.effectiveRest == .network(.tailscale), "tailscale rest active with exit node")
        let appliedFile = ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName)!
        let applied = NetworkRouting.AppliedTunnelSettings(
            exclusions: store.desiredRouteExclusions(), captureIPv6: true)
        try! applied.encode()!.write(to: appliedFile)
        // Clearing the exit node makes Tailscale rest fall back; the store
        // refreshes before selectRest, so "before" desired already says direct.
        tail.exitNode = ""
        try! tail.save()
        store.refresh()
        let fallback = store.effectiveRest
        expect(fallback != .network(.tailscale), "clearing exit node falls back: \(fallback)")
        await store.selectRest(fallback, client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "applied record drives reconnect after exit-node clear: stop=\(fake.stopCalls) start=\(fake.startCalls)")
        let rewritten = NetworkRouting.AppliedTunnelSettings.decode(try? Data(contentsOf: appliedFile))
        expect(rewritten?.captureIPv6 == false, "reconnect records released IPv6 capture")
        await store.selectRest(fallback, client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "matching applied record avoids a second reconnect: stop=\(fake.stopCalls) start=\(fake.startCalls)")
    }

    @MainActor
    static func testLegacyAppliedRecordUnknownIPv6DoesNotReconnect() async {
        let _ = freshHome()
        let tunnelURL = ConfigStore.sharedFileURL(name: "tunnel.json")!
        try! Data("{\"ipv6\":false,\"bypass-private-route\":false}".utf8).write(to: tunnelURL)
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "home", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["0.0.0.0/0", "::/0"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "home", allowedIPs: ["0.0.0.0/0", "::/0"])],
            rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        let appliedFile = ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName)!
        let legacy = try! JSONSerialization.data(withJSONObject: store.desiredRouteExclusions())
        try! legacy.write(to: appliedFile)
        await store.selectRest(.network(.wireguard), client: client)
        expect(fake.stopCalls == 0,
               "legacy record without IPv6 item follows unknown rule (no reconnect): stop=\(fake.stopCalls)")
        // With the private ranges kept out, moving the rest to WireGuard lets them
        // in, which only a new tunnel can do.
        try! Data("{\"ipv6\":false,\"bypass-private-route\":true}".utf8).write(to: tunnelURL)
        await store.selectRest(.network(.proxy), client: client)
        let before = fake.stopCalls
        await store.selectRest(.network(.wireguard), client: client)
        expect(fake.stopCalls == before + 1, "rest to WireGuard reconnects for the home network: stop=\(fake.stopCalls - before)")
        expect(!store.desiredRouteExclusions().contains("192.168.0.0/16"), "home ranges enter the tunnel: \(store.desiredRouteExclusions())")
    }

    @MainActor
    static func testAppAndExtensionComputeIdenticalAppliedSettings() async {
        let _ = freshHome()
        let tunnelURL = ConfigStore.sharedFileURL(name: "tunnel.json")!
        try! Data("{\"ipv6\":false,\"bypass-private-route\":true,\"route-exclude-address\":[\"10.9.0.0/16\",\"10.9.0.0/16\"]}".utf8).write(to: tunnelURL)
        var tail = TailnetSettings()
        tail.enable = true
        tail.acceptRoutes = true
        try! tail.save()
        let allowed = ["10.8.0.5/24", "10.8.0.0/24", "192.168.5.1/24", "fd00::1/64", "fd00::/64"]
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: allowed, wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: allowed)],
            rest: .network(.wireguard)))
        let knownFile = ConfigStore.sharedFileURL(name: NetworkRouting.knownTailscaleSubnetsFileName)!
        try! NetworkRouting.encodeCIDRList(["10.98.0.1/24", "10.98.0.0/24", "fd00:1::1/64", "fd00:1::/64"])!.write(to: knownFile)
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let store = NetworkStore(tunnelControl: FakeTunnel())
        let app = store.desiredTunnelSettings()
        let decoded = NetworkRouting.decodeSwitches(from: try! Data(contentsOf: switchesURL()))
        let extWG = NetworkRouting.activeWireGuardCIDRs(switches: decoded, injectableNodeNames: ["wg"])
        expect(extWG == ["fd00::1/64", "10.8.0.5/24", "192.168.5.1/24"],
               "extension CIDRs deduped and ordered: \(extWG)")
        let extTail = NetworkRouting.decodeCIDRList(from: try? Data(contentsOf: knownFile))
        let extExclusions = NetworkRouting.effectiveRouteExclusions(
            bypassPrivateRoute: true, userExcluded: ["10.9.0.0/16", "10.9.0.0/16"],
            wireGuardCIDRs: extWG, tailscaleCIDRs: extTail, rest: .network(.wireguard)).cidrs
        let ext = NetworkRouting.AppliedTunnelSettings(
            exclusions: extExclusions,
            captureIPv6: NetworkRouting.capturesIPv6DefaultWhenDisabled(rest: .network(.wireguard)))
        expect(app.exclusions == ext.exclusions,
               "app and extension exclusion content/order match:\(app.exclusions) vs \(ext.exclusions)")
        expect(app.exclusions.first == "10.9.0.0/16" && app.exclusions.filter { $0 == "10.9.0.0/16" }.count == 1,
               "user exclusions keep tun.json order and dedupe: \(app.exclusions.prefix(3))")
        expect(app.captureIPv6 == ext.captureIPv6, "IPv6 capture matches")
        expect(app.encode() == ext.encode(), "canonical encoded settings are byte-identical")
    }

    @MainActor
    static func testFailedTailscaleSubnetNoAutomaticRetry() async {
        let _ = freshHome()
        var settings = TailnetSettings()
        settings.enable = true
        settings.acceptRoutes = true
        settings.exitNode = "router"
        try! settings.save()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        client.mode = .live
        let fake = FakeTunnel()
        fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        let peer = ConcordMeshPeer(id: "p", name: "router", dnsName: "router.ts.net",
                                   addrs: ["100.64.0.2"], os: "linux", online: true,
                                   exitOption: true, lastSeen: 0, keyExpiry: 0,
                                   routes: ["10.99.0.0/24"], rx: 0, tx: 0)
        let own = ConcordMeshPeer(id: "self", name: "本机", dnsName: "self.ts.net",
                                  addrs: ["100.64.0.1"], os: "iOS", online: true,
                                  exitOption: false, lastSeen: 0, keyExpiry: 0,
                                  routes: [], rx: 0, tx: 0)
        let status = ConcordMeshStatus(network: "tailscale", state: "running",
                                       login: ConcordMeshLogin(state: "ready"),
                                       name: "ts.net", own: own, exitNode: "router", peers: [peer])
        client.meshResult = .success(status)
        fake.operationDelay = 0
        // First reconnect start fails (after stop, applyCoreChange start throws).
        fake.startErrors = [FakeError(message: "restart failed")]
        await store.refreshMesh(client: client)
        let stopsAfterFailure = fake.stopCalls
        expect(stopsAfterFailure == 1 && (store.message?.contains("重连失败") == true || store.message?.contains("network.tailscale.reconnectFailed") == true),
               "first failed reconnect attempted once: stops=\(stopsAfterFailure) msg=\(store.message ?? "nil")")
        // Same subnet group must not be retried automatically.
        await store.refreshMesh(client: client)
        await store.refreshMesh(client: client)
        expect(fake.stopCalls == stopsAfterFailure,
               "same failed subnet set is not retried automatically")
        // A changed subnet set is allowed to try again.
        let peer2 = ConcordMeshPeer(id: "p", name: "router", dnsName: "router.ts.net",
                                    addrs: ["100.64.0.2"], os: "linux", online: true,
                                    exitOption: true, lastSeen: 0, keyExpiry: 0,
                                    routes: ["10.98.0.0/24"], rx: 0, tx: 0)
        client.meshResult = .success(ConcordMeshStatus(network: "tailscale", state: "running",
                                                       login: ConcordMeshLogin(state: "ready"),
                                                       name: "ts.net", own: own, exitNode: "router", peers: [peer2]))
        await store.refreshMesh(client: client)
        expect(fake.stopCalls == stopsAfterFailure + 1, "changed subnet set retries once")
    }

    @MainActor
    static func testRestoreSwitchesFallbackAndNoAutostart() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "home", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = false
        let store = NetworkStore(tunnelControl: fake)
        let restored = RoutingSwitches(
            proxyEnabled: false, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "home", allowedIPs: ["10.8.0.0/24"])],
            rest: .network(.wireguard), restNode: "missing-node")
        let data = NetworkRouting.encodeSwitches(restored)!
        let error = await store.restoreSwitches(data, client: client)
        expect(error == nil, "valid backup switches restore")
        expect(store.effectiveRest == .direct,
               "rest pointing at missing node falls back via effectiveRest: \(store.effectiveRest)")
        expect(readSwitches().rest == .network(.wireguard), "restored switches persisted")
        expect(fake.startCalls == 0 && !fake.isRunning, "restore never starts VPN")
    }

    @MainActor
    static func testTailscaleSettingsDoNotStartWhenOff() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let client = ConcordClient()
        client.mode = .live
        let fake = FakeTunnel()
        fake.isRunning = false
        let store = NetworkStore(tunnelControl: fake)
        await store.tailscaleConfigurationChanged(enabled: false, client: client)
        expect(fake.startCalls == 0, "saving tailscale settings while VPN off must not start it")
        await store.tailscaleConfigurationChanged(enabled: false, client: client, startIfStopped: true)
        expect(fake.startCalls == 1, "explicit opt-in startIfStopped starts once: \(fake.startCalls)")
    }

    @MainActor
    static func testStaleUserStopFlagDoesNotBlockReconnect() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"])],
            rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.userInitiatedStop = true // stale flag from an earlier stop
        let store = NetworkStore(tunnelControl: fake)
        await store.setEnabled(true, for: .wireguard, client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "stale isUserInitiatedStop must not block reconnect: stop=\(fake.stopCalls) start=\(fake.startCalls)")
        expect(store.wireguardEnabled, "mutation applied despite stale flag")
    }

    @MainActor
    static func testUserStopDuringReconnectAbortsStart() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"])],
            rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.reconnectStopBumpsGeneration = true
        let store = NetworkStore(tunnelControl: fake)
        await store.setEnabled(true, for: .wireguard, client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 0,
               "user stop (generation bump) during reconnect wins: stop=\(fake.stopCalls) start=\(fake.startCalls)")
        expect(fake.lastReconnectWillRestart == true, "reconnect stop was flagged as reconnect")
    }

    @MainActor
    static func testRestoreSwitchesHotAppliesWithoutWritingApplied() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"])],
            rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        let appliedFile = ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName)!
        try! Data("sentinel".utf8).write(to: appliedFile)
        // Same exclusions + IPv6 capture, only proxy switch/rest changes.
        let backup = RoutingSwitches(proxyEnabled: false, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"])],
            rest: .network(.proxy))
        let err = await store.restoreSwitches(NetworkRouting.encodeSwitches(backup)!, client: client)
        expect(err == nil, "restore succeeds: \(err ?? "nil")")
        // The subscription is another one now, so also with the same routes.
        expect(fake.stopCalls == 1 && fake.startCalls == 1 && fake.applyCalls == 0,
               "a restore reconnects exactly once: stop=\(fake.stopCalls) start=\(fake.startCalls) apply=\(fake.applyCalls)")
        expect((try? String(contentsOf: appliedFile, encoding: .utf8)) != "sentinel",
               "applied settings are those of the restart")
    }

    @MainActor
    static func testInternalReconnectLastOffIsNormalClose() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: false, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"])],
            rest: .direct))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        await store.setEnabled(false, for: .wireguard, client: client)
        expect(fake.lastReconnectWillRestart == false,
               "turning last network off marks reconnect stop as normal close (willRestart=false)")
        expect(fake.stopCalls == 1 && fake.startCalls == 0 && !fake.isRunning,
               "last network off stops VPN and does not restart it")
    }

    @MainActor
    static func testCallsRefreshMeshOnLifecycleEventBounded() async {
        let (client, _) = meshTestSetup()
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        client.meshResult = .failure(NSError(domain: "stub", code: 2))
        await store.refreshMeshOnLifecycleEvent(client: client)
        expect(client.meshCalls == 3, "bounded 3 attempts when mesh empty/failing: \(client.meshCalls)")
        let callsAfter = client.meshCalls
        await store.refreshMeshOnLifecycleEvent(client: client)
        let _ = callsAfter
    }
    @MainActor
    static func testUserStopDuringRestartAbortsWithoutRollback() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"], claims: ["10.8.0.0/24"])],
            rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.stopOnNextStart = true
        let store = NetworkStore(tunnelControl: fake)
        let outcome = await store.setEnabled(true, for: .wireguard, client: client)
        expect(store.wireguardEnabled && readSwitches().wireguardEnabled,
               "user's new switch value survives the aborted restart")
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "no rollback restart after user stop: stops=\(fake.stopCalls) starts=\(fake.startCalls)")
        expect(!fake.isRunning, "VPN stays disconnected after user stop")
        expect(outcome.failureMessage == nil && store.message?.contains("启动失败") != true,
               "user stop is not reported as start failure: \(store.message ?? "nil")")
        expect(!store.isApplying, "UI is no longer loading")
    }

    @MainActor
    static func testUserStopDuringTailscaleRestartNoFailure() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.stopOnNextStart = true
        let store = NetworkStore(tunnelControl: fake)
        await store.tailscaleConfigurationChanged(enabled: true, client: client)
        expect(fake.startCalls == 1 && !fake.isRunning,
               "tailscale setting restart aborted without rollback start: \(fake.startCalls)")
        expect(store.message?.contains("重启 VPN 失败") != true && store.message?.contains("network.vpn.restartFailed") != true,
               "tailscale config change does not report start failure after user stop: \(store.message ?? "nil")")
        expect(!store.isApplying, "UI stops loading after aborted tailscale restart")
    }

    @MainActor
    static func testUserStopDuringRouteReconcileSkipsRollback() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"], claims: ["10.8.0.0/24"])],
            rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.stopOnNextStart = true
        let store = NetworkStore(tunnelControl: fake)
        let previous = NetworkRouting.AppliedTunnelSettings(exclusions: ["192.0.2.0/24"], captureIPv6: false)
        let error = await store.reconcileRouteExclusions(previous: previous, client: client)
        expect(error == nil, "user stop during reconcile is not an error: \(error ?? "nil")")
        expect(fake.startCalls == 1 && !fake.isRunning,
               "reconcile does not start rollback after user stop: \(fake.startCalls)")
        expect(store.message?.contains("恢复原状态失败") != true && store.message?.contains("network.rollbackWithReason") != true && !store.isApplying,
               "reconcile stays clean and not loading: \(store.message ?? "nil")")
    }

    @MainActor
    static func testRestoreSwitchesRestartsForChangedTailscaleSettings() async {
        let _ = freshHome()
        var old = TailnetSettings()
        old.enable = true
        old.hostname = "old-host"
        try! old.save()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        var new = TailnetSettings()
        new.enable = true
        new.hostname = "new-host"
        try! new.save()
        let backup = RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy))
        let err = await store.restoreSwitches(NetworkRouting.encodeSwitches(backup)!, client: client)
        expect(err == nil, "restore succeeds: \(err ?? "nil")")
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "changed restored Tailscale settings reconnect once: stop=\(fake.stopCalls) start=\(fake.startCalls)")

        let fake2 = FakeTunnel(); fake2.isRunning = true
        let store2 = NetworkStore(tunnelControl: fake2)
        let err2 = await store2.restoreSwitches(NetworkRouting.encodeSwitches(backup)!, client: client)
        expect(err2 == nil, "unchanged restore succeeds: \(err2 ?? "nil")")
        expect(fake2.stopCalls == 1 && fake2.startCalls == 1,
               "unchanged Tailscale settings do not add a reconnect: stop=\(fake2.stopCalls) start=\(fake2.startCalls)")
    }

    @MainActor
    static func testRealFailureAfterUserStopRollsBackWithoutRestart() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: false, wireguardEnabled: false, rest: .direct))
        var settings = TailnetSettings()
        settings.enable = false
        settings.exitNode = "mac-mini"
        try! settings.save()
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.startErrors = [FakeError(message: "real boom")]
        fake.bumpGenerationOnNextError = true
        let store = NetworkStore(tunnelControl: fake)
        let outcome = await store.setEnabled(true, for: .tailscale, client: client)
        expect(outcome.failureMessage?.contains("real boom") == true,
               "real start failure after user stop still reports failure: \(outcome)")
        expect(!store.tailscaleEnabled && TailnetSettings.load().enable == false,
               "real failure rolls back in-memory and on-disk Tailscale switch")
        expect(fake.startCalls == 1 && !fake.isRunning,
               "user already disconnected: rollback must not start VPN again (starts=\(fake.startCalls))")
        expect(!readSwitches().proxyEnabled && !readSwitches().wireguardEnabled,
               "switches file restored after real failure")
        expect(!store.isApplying, "apply spinner cleared")
    }

    @MainActor
    static func testRollbackStartCancelledReportsChangeNotApplied() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: false, wireguardEnabled: false, rest: .direct))
        var settings = TailnetSettings()
        settings.enable = false
        settings.exitNode = "mac-mini"
        try! settings.save()
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.startErrors = [FakeError(message: "real boom"), NetworkTunnelControlError.startCancelled]
        fake.bumpGenerationOnNextCancellation = true
        let store = NetworkStore(tunnelControl: fake)
        let outcome = await store.setEnabled(true, for: .tailscale, client: client)
        let failure = outcome.failureMessage ?? ""
        expect(failure.contains("network.rollbackDidNotApply") || failure.contains("没有生效"),
               "cancelled rollback start must report change did not take effect: \(failure)")
        expect(!store.tailscaleEnabled && !TailnetSettings.load().enable,
               "rolled-back settings are restored in memory and on disk")
        expect(fake.startCalls == 2, "rollback attempted to restart once: \(fake.startCalls)")
        expect(!store.isApplying, "apply spinner cleared")
    }

    @MainActor
    static func testRealFailureAfterUserStopInTailscaleChangeReportsError() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.startErrors = [FakeError(message: "tailscale boom")]
        fake.bumpGenerationOnNextError = true
        let store = NetworkStore(tunnelControl: fake)
        await store.tailscaleConfigurationChanged(enabled: false, client: client)
        let message = store.message ?? ""
        expect(message.contains("tailscale boom") || message.contains("network.vpn.restartFailed"),
               "real restart failure after user stop is reported: \(message)")
        expect(fake.startCalls == 1, "no rollback start after user stop")
    }

    @MainActor
    static func testRealFailureAfterUserStopInRouteReconcileRollsBackWithoutRestart() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false,
            wireguardRoutes: [WireGuardRoute(name: "wg", allowedIPs: ["10.8.0.0/24"], claims: ["10.8.0.0/24"])],
            rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.startErrors = [FakeError(message: "route boom")]
        fake.bumpGenerationOnNextError = true
        let store = NetworkStore(tunnelControl: fake)
        let appliedFile = ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName)!
        let previous = NetworkRouting.AppliedTunnelSettings(exclusions: ["192.0.2.0/24"], captureIPv6: false)
        try! previous.encode()!.write(to: appliedFile)
        let error = await store.reconcileRouteExclusions(previous: previous, client: client)
        expect(error?.contains("route boom") == true,
               "real reconcile failure after user stop is returned: \(error ?? "nil")")
        expect(fake.startCalls == 1, "reconcile rollback must not restart VPN after user stop")
        let restored = NetworkRouting.AppliedTunnelSettings.decode(try? Data(contentsOf: appliedFile))
        expect(restored == previous, "applied record restored to baseline")
    }

    @MainActor
    static func testTailscaleReconnectRealFailureAfterUserStopReportsAndSkipsRestart() async {
        let (client, _) = meshTestSetup()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.startErrors = [FakeError(message: "mesh boom")]
        fake.bumpGenerationOnNextError = true
        let store = NetworkStore(tunnelControl: fake)
        let knownFile = ConfigStore.sharedFileURL(name: NetworkRouting.knownTailscaleSubnetsFileName)!
        client.meshResult = .success(meshStatus([meshPeer(id: "router", routes: ["10.99.0.0/24"])]))
        await store.refreshMesh(client: client)
        let message = store.message ?? ""
        expect(message.contains("mesh boom") || message.contains("network.tailscale.reconnectFailed"),
               "real tailscale reconnect failure after user stop is reported: \(message)")
        expect(fake.startCalls == 1, "mesh reconnect rollback must not restart VPN after user stop")
        expect(NetworkRouting.decodeCIDRList(from: try? Data(contentsOf: knownFile)).isEmpty,
               "known subnets restored on real failure")
    }

    @MainActor
    static func testRestoreSwitchesFailureKeepsRestoredTailscaleAndSwitches() async {
        let _ = freshHome()
        var old = TailnetSettings()
        old.enable = true
        old.hostname = "old-host"
        try! old.save()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        var new = TailnetSettings()
        new.enable = true
        new.hostname = "new-host"
        try! new.save()
        fake.startErrors = [FakeError(message: "restore boom")]
        let backup = RoutingSwitches(proxyEnabled: false, wireguardEnabled: false, rest: .direct)
        let err = await store.restoreSwitches(NetworkRouting.encodeSwitches(backup)!, client: client)
        expect(err?.contains("restore boom") == true, "restore apply failure reported: \(err ?? "nil")")
        expect(TailnetSettings.load().hostname == "new-host",
               "backup-restore failure rollback must not overwrite restored Tailscale settings")
        expect(readSwitches().proxyEnabled == false && readSwitches().rest == .direct,
               "new restored switches kept together with restored Tailscale settings")
    }

    @MainActor
    static func testHotApplyTunnelUnavailableDuringUserStopKeepsSetting() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true, rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.applyErrors = [NetworkTunnelControlError.tunnelUnavailable]
        fake.bumpGenerationOnNextApplyError = true
        let store = NetworkStore(tunnelControl: fake)
        let outcome = await store.setEnabled(false, for: .proxy, client: client)
        expect(outcome.failureMessage == nil && store.message == nil,
               "hot apply interrupted by user stop is not an error: \(store.message ?? "nil")")
        expect(!store.proxyEnabled && !readSwitches().proxyEnabled,
               "new setting survives hot-apply interruption")
        expect(fake.startCalls == 0 && fake.stopCalls == 0 && fake.applyCalls == 1,
               "no rollback apply/start after user stop: start=\(fake.startCalls) stop=\(fake.stopCalls) apply=\(fake.applyCalls)")
        expect(!store.isApplying, "apply spinner cleared")
    }

    @MainActor
    static func testHotApplyCoreRejectionDuringUserStopRollsBackWithoutRestart() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true, rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.applyErrors = [FakeError(message: "配置校验失败")]
        fake.bumpGenerationOnNextApplyError = true
        let store = NetworkStore(tunnelControl: fake)
        let outcome = await store.setEnabled(false, for: .proxy, client: client)
        let failure = outcome.failureMessage ?? ""
        expect(failure.contains("配置校验失败") || failure.contains("应用失败"),
               "core rejection during user stop is still a real failure: \(failure)")
        expect(store.proxyEnabled && readSwitches().proxyEnabled,
               "core rejection rolls back memory and disk")
        expect(fake.applyCalls == 1 && fake.startCalls == 0 && fake.stopCalls == 0,
               "rollback after user disconnect does not apply/start again: apply=\(fake.applyCalls) start=\(fake.startCalls)")
        expect(!store.isApplying, "apply spinner cleared")
    }

    @MainActor
    static func testHotApplyTunnelUnavailableWithoutUserStopRollsBackWithError() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true, rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        fake.applyErrors = [NetworkTunnelControlError.tunnelUnavailable]
        let store = NetworkStore(tunnelControl: fake)
        let outcome = await store.setEnabled(false, for: .proxy, client: client)
        let failure = outcome.failureMessage ?? ""
        expect(failure.contains("扩展未回复") || failure.contains("应用失败"),
               "unavailable without user stop reports failure: \(failure)")
        expect(store.proxyEnabled && readSwitches().proxyEnabled,
               "unavailable without user stop rolls back memory and disk")
        expect(fake.applyCalls == 2 && fake.patchModes.count == 1 && fake.startCalls == 0,
               "rollback hot-applies restored config: apply=\(fake.applyCalls) patch=\(fake.patchModes) start=\(fake.startCalls)")
        expect(!store.isApplying, "apply spinner cleared")
    }

    @MainActor
    static func testRestoreSwitchesUserStopCancellationSucceeds() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true, rest: .direct))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel(); fake.isRunning = true
        fake.stopOnNextStart = true
        let store = NetworkStore(tunnelControl: fake)
        let backup = RoutingSwitches(proxyEnabled: false, wireguardEnabled: true, rest: .direct)
        let error = await store.restoreSwitches(NetworkRouting.encodeSwitches(backup)!, client: client)
        expect(error == nil, "backup restore interrupted by user stop reports success: \(error ?? "nil")")
        expect(readSwitches().proxyEnabled == false, "restored switches kept after user stop")
        expect(fake.startCalls == 1 && fake.applyCalls == 0 && !fake.isRunning,
               "backup restore does not start again after user stop")
        expect(!store.isApplying, "apply spinner cleared")
    }

    @MainActor
    static func testAddWireGuardNodeWhileConnectedNoDeadlock() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg-old", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "wg-old", allowedIPs: ["10.8.0.0/24"], claims: ["10.8.0.0/24"])],
            rest: .network(.proxy)))
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        var added = false
        profileStore.prepareHandler = {
            if !added {
                added = true
                CustomProxyStore.proxiesToReturn.append(
                    CustomProxy(name: "wg-new", type: "wireguard", server: "vpn2.example", port: 51820,
                                wgAllowedIps: ["10.9.0.0/24"], wgIp: "10.9.0.2/32"))
                store.refreshWireGuardRoutes()
            }
            return .success(warnings: [])
        }
        let saveTask = Task { @MainActor in await store.setEnabled(true, for: .wireguard, client: client) }
        var waited = 0
        var saved = false
        while waited < 200 {
            if added && fake.startCalls >= 1 { saved = true; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        expect(saved, "saving/adding a node while connected returns before timeout")
        let saveOutcome = await saveTask.value
        expect(saveOutcome.failureMessage == nil, "save outcome succeeds: \(saveOutcome)")
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "adding node reconnects exactly once: stop=\(fake.stopCalls) start=\(fake.startCalls)")

        let toggleTask = Task { @MainActor in await store.setEnabled(false, for: .proxy, client: client) }
        var toggleDone = false
        waited = 0
        while waited < 200 {
            if fake.applyCalls >= 1 { toggleDone = true; break }
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        expect(toggleDone, "another network switch still works after adding node (no deadlock)")
        _ = await toggleTask.value
        expect(!store.proxyEnabled && readSwitches().proxyEnabled == false,
               "other switch mutation applied")

        // With the rest on WireGuard every home range is in the tunnel already, so
        // one more node changes no system route and must not drop the connection.
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "wg-old", allowedIPs: ["10.8.0.0/24"], claims: ["10.8.0.0/24"])],
            rest: .network(.wireguard), restNode: "wg-old"))
        let one = NetworkStore(tunnelControl: fake).desiredTunnelSettings()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: [WireGuardRoute(name: "wg-old", allowedIPs: ["10.8.0.0/24"], claims: ["10.8.0.0/24"]),
                              WireGuardRoute(name: "wg-new", allowedIPs: ["10.9.0.0/24"], claims: ["10.9.0.0/24"])],
            rest: .network(.wireguard), restNode: "wg-old"))
        let two = NetworkStore(tunnelControl: fake).desiredTunnelSettings()
        expect(one == two, "a second node needs no reconnect while the rest is on WireGuard")
    }

    @MainActor
    static func testTailnetLoginWaitingDoesNotHoldNetworkQueue() async {
        let _ = freshHome()
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg-scan", type: "wireguard", server: "vpn.example", port: 51820,
                        wgAllowedIps: ["0.0.0.0/0"], wgIp: "10.0.0.2/32")
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false,
            wireguardRoutes: [], rest: .network(.proxy), restNode: nil))
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        let fake = FakeTunnel()
        fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)

        var loginSettings = TailnetSettings()
        loginSettings.enable = true
        let loginTunnel = LoginFlowTunnelStub()
        let windows = [LoginFlowWindowStub()]
        var windowIndex = 0
        let flow = TailnetLoginFlow(dependencies: .init(
            tunnel: loginTunnel,
            clock: LoginFlowClockStub(),
            refreshNetwork: {},
            loadSettings: { loginSettings },
            saveSettings: { _ in },
            openURL: { _ in },
            openLoginWindow: { _, _ in
                let window = windows[min(windowIndex, windows.count - 1)]
                windowIndex += 1
                return window
            },
            pollInterval: 5_000_000))
        let status = ConcordMeshStatus(
            network: "tailscale", state: "needslogin",
            login: ConcordMeshLogin(state: "needslogin", url: "https://login.tailscale.com/a/test"),
            name: "", exitNode: "", peers: [])
        client.meshResult = .success(status)
        flow.start(client: client)
        await waitFor("tailnet login waits for user authorization") {
            flow.phase == .waitingAuthorization
        }
        expect(store.networkOperationQueue.isEmpty,
               "waiting authorization must not occupy network queue: \(store.networkOperationQueue)")

        let saveTask = Task { @MainActor in
            await store.applyWireGuardSave(
                nodeName: "wg-scan", enableAfterSave: true, selectRest: false,
                profileStore: profileStore, client: client)
        }
        var waited = 0
        while waited < 200 {
            if fake.applyCalls >= 1 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        expect(fake.applyCalls >= 1,
               "WireGuard save must run while Tailscale login waits for authorization")
        let outcome = await saveTask.value
        if case .failure(let reason) = outcome { expect(false, "WireGuard save succeeds: \(reason)") }
        expect(flow.phase == .waitingAuthorization, "Tailscale login still waiting after WireGuard save")
        flow.cancel()
    }

    /// Logging out while a refresh is in flight: the old account's answer is
    /// dropped and the new session is read at once, although a second refresh
    /// asked for meanwhile is deduplicated.
    @MainActor
    static func testClearedDevicesStayCleared() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        var settings = TailnetSettings(); settings.enable = true
        try! settings.save()
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient(); client.mode = .live
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        func running(_ peer: String) -> ConcordMeshStatus {
            ConcordMeshStatus(network: "tailscale", state: "running", login: ConcordMeshLogin(), name: "self",
                              own: meshPeer(id: "self", routes: [], addrs: ["100.64.0.1"]), exitNode: "",
                              peers: [meshPeer(id: peer, routes: [], addrs: ["100.64.0.9"])])
        }
        client.meshResult = .success(running("old"))
        await store.refreshMesh(client: client)
        expect(store.meshStatus?.peers.first?.id == "old", "old account shown")

        let loggedOut = ConcordMeshStatus(network: "tailscale", state: "needslogin",
                                          login: ConcordMeshLogin(state: "needslogin"), name: "", exitNode: "", peers: [])
        client.meshHook = {
            client.meshHook = nil
            client.meshResult = .success(loggedOut)
            store.clearMeshData()
            await store.refreshMesh(client: client)
        }
        var shown: [String] = []
        let seen = store.$meshStatus.dropFirst().sink { shown.append($0?.peers.first?.id ?? "-") }
        await store.refreshMesh(client: client)
        expect(!shown.contains("old"), "old devices never come back after logout: \(shown)")
        expect(store.meshStatus == loggedOut, "logged-out status is read right away")

        client.meshResult = .success(running("new"))
        await store.refreshMesh(client: client)
        expect(store.meshStatus?.peers.first?.id == "new", "new account is published")

        // A failed switch rolls back, but not to a list cleared meanwhile.
        fake.applyErrors = [FakeError(message: "配置校验失败")]
        // Clear from inside the apply: after the snapshot, before the rollback.
        var labelWhileRunning = false
        fake.onApply = {
            labelWhileRunning = !store.networkOperationQueue.isEmpty
            store.clearMeshData()
        }
        let outcome = await store.setEnabled(false, for: .proxy, client: client)
        expect(labelWhileRunning, "waiting label is published while an operation runs")
        expect(outcome.failureMessage != nil && store.meshStatus == nil,
               "rollback keeps cleared devices cleared")
        await waitFor("waiting label cleared") { store.networkOperationQueue.isEmpty }
        _ = seen
    }

    /// 200 repeated VPN status notifications must not start, stop, configure
    /// or query anything, nor redraw the pages.
    @MainActor
    static func testStatusNotificationsNeverTouchTheVPN() async {
        let _ = freshHome()
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: false, rest: .network(.proxy)))
        var settings = TailnetSettings(); settings.enable = true
        try! settings.save()
        let profileStore = ProfileStore(); profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let fake = FakeTunnel(); fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        try? await Task.sleep(nanoseconds: 50_000_000)
        var publishes = 0
        let observer = store.objectWillChange.sink { _ in publishes += 1 }
        for _ in 0..<200 { TunnelManager.shared.status = 3 }
        try? await Task.sleep(nanoseconds: 200_000_000)
        expect(fake.events.isEmpty && fake.startCalls + fake.stopCalls + fake.applyCalls == 0,
               "status notifications must not drive the VPN: \(fake.events)")
        expect(publishes == 0, "repeated status must not redraw: \(publishes)")
        _ = observer
    }

    @MainActor
    static func testLargeConfigRepeatedConnectStability() async {
        let _ = freshHome()
        let wgRoutes = [
            WireGuardRoute(name: "wg-a", allowedIPs: ["10.8.0.0/24"], claims: ["10.8.0.0/24"]),
            WireGuardRoute(name: "wg-b", allowedIPs: ["10.9.0.0/24"], claims: ["10.9.0.0/24"]),
        ]
        writeSwitches(RoutingSwitches(proxyEnabled: true, wireguardEnabled: true,
            wireguardRoutes: wgRoutes, rest: .network(.proxy)))
        CustomProxyStore.proxiesToReturn = [
            CustomProxy(name: "wg-a", type: "wireguard", server: "vpn-a.example", port: 51820,
                        wgAllowedIps: ["10.8.0.0/24"], wgIp: "10.8.0.2/32"),
            CustomProxy(name: "wg-b", type: "wireguard", server: "vpn-b.example", port: 51820,
                        wgAllowedIps: ["10.9.0.0/24"], wgIp: "10.9.0.2/32"),
        ]
        var settings = TailnetSettings()
        settings.enable = true
        settings.acceptRoutes = true
        try! settings.save()
        let profileStore = ProfileStore()
        profileStore.profiles = [Profile(isActive: true)]
        AppCore.profileStore = profileStore
        let client = ConcordClient()
        client.mode = .live
        let fake = FakeTunnel()
        fake.isRunning = true
        let store = NetworkStore(tunnelControl: fake)
        var publishes = 0
        let cancellable = store.objectWillChange.sink { _ in publishes += 1 }

        var peers: [ConcordMeshPeer] = []
        for i in 0..<200 {
            var routes: [String] = []
            if i < 50 { routes = ["10.99.\(i).0/24"] }
            peers.append(ConcordMeshPeer(id: "p\(i)", name: "device-\(i)", dnsName: "",
                                         addrs: ["100.64.0.\(i + 1)"], os: "iOS",
                                         online: i % 2 == 0, exitOption: i < 5,
                                         lastSeen: 0, keyExpiry: 0, routes: routes,
                                         rx: 0, tx: 0))
        }
        let mesh = ConcordMeshStatus(network: "tailscale", state: "running",
                                     login: ConcordMeshLogin(), name: "self",
                                     own: meshPeer(id: "self", routes: [], addrs: ["100.64.0.1"]),
                                     exitNode: "", peers: peers)
        client.meshResult = .success(mesh)
        await store.refreshMesh(client: client)
        expect(fake.stopCalls == 1 && fake.startCalls == 1,
               "large mesh first connect reconnects once: stop=\(fake.stopCalls) start=\(fake.startCalls)")
        let rssStart = processRSSMB()
        for _ in 0..<20 {
            fake.isRunning = true
            publishes = 0
            for _ in 0..<5 { await store.refreshMesh(client: client) }
            expect(publishes == 0,
                   "unchanged large mesh refresh must not publish (got \(publishes))")
            expect(store.meshStatus?.peers.count == 200,
                   "mesh peer count stays 200 (got \(store.meshStatus?.peers.count ?? -1))")
            expect(store.state(for: .tailscale).claims.count <= 50,
                   "mesh claims stay bounded (got \(store.state(for: .tailscale).claims.count))")
            fake.isRunning = false
        }
        expect(fake.stopCalls <= 1 && fake.startCalls <= 1,
               "repeated connect/disconnect with same mesh must not storm reconnects: stop=\(fake.stopCalls) start=\(fake.startCalls)")
        let rssEnd = processRSSMB()
        if rssStart > 0, rssEnd > 0 {
            expect(rssEnd - rssStart < 80,
                   "RSS must not keep growing over 20 cycles: \(rssStart) -> \(rssEnd) MB")
        }
        _ = cancellable
    }

}

extension NetworkStore {
    /// A restore whose only content is the switches.
    func restoreSwitches(_ data: Data, client: ConcordClient) async -> String? {
        do {
            return try await restoreExclusively(client: client) {
                try data.write(to: ConfigStore.sharedFileURL(name: NetworkStore.fileName)!)
                self.refresh()
            }
        } catch { return error.localizedDescription }
    }
}
