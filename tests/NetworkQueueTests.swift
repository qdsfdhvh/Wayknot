// The network operation queue with the real NetworkStore, the real
// ProfileStore.prepareWireGuardNodes, the real WireGuard apply coordinator
// and the real Tailscale login flow. Only the system tunnel is a stand-in.
import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@MainActor
func waitFor(_ what: String, seconds: Double = 30, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    expect(condition(), "timed out: \(what)")
}

/// The coordinator has nothing running or waiting (read from what it saved).
@MainActor func idle(_ coordinator: WireGuardApplyCoordinator) -> Bool {
    guard coordinator.progress == nil, NetworkStore.shared.networkOperationQueue.isEmpty,
          let data = UserDefaults.standard.data(forKey: WireGuardApplyCoordinator.storageKey),
          let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
    return (saved["pending"] as? [Any])?.isEmpty == true
}

@MainActor var tunnel: TunnelManager { TunnelManager.shared }

@MainActor
func wireGuard(_ name: String, range: String = "10.8.0.0/24") -> CustomProxy {
    CustomProxy(name: name, type: "wireguard", server: "vpn.example", port: 51820,
                wgAllowedIps: [range], wgIp: "10.0.0.2/32")
}

@MainActor
struct Scene {
    let profileStore = ProfileStore()
    let client = ConcordClient()
    var store: NetworkStore { NetworkStore.shared }

    init(wireGuardOn: Bool, nodes: [CustomProxy], running: Bool = true) {
        ConfigStore.home = FileManager.default.temporaryDirectory
            .appendingPathComponent("wayknot-queue-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: ConfigStore.home, withIntermediateDirectories: true)
        CustomProxyStore.proxiesToReturn = nodes
        let switches = RoutingSwitches(proxyEnabled: true, wireguardEnabled: wireGuardOn,
                                       wireguardRoutes: [], rest: .network(.proxy), restNode: nil)
        try! NetworkRouting.encodeSwitches(switches)!.write(to: ConfigStore.sharedFileURL(name: NetworkStore.fileName)!)
        profileStore.profiles = [Profile(isActive: true)]
        profileStore.client = client
        AppCore.profileStore = profileStore
        client.mode = .live
        tunnel.reset(running: running)
        UserDefaults.standard.removeObject(forKey: WireGuardApplyCoordinator.storageKey)
        store.refresh()
        recordApplied()
    }

    /// What the extension writes when it starts.
    func recordApplied() {
        try! store.desiredTunnelSettings().encode()!
            .write(to: ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName)!)
    }

    func savedWireGuardOn() -> Bool {
        let data = try! Data(contentsOf: ConfigStore.sharedFileURL(name: NetworkStore.fileName)!)
        guard case .success(let value) = NetworkRouting.parseSwitches(from: data) else { return false }
        return value.wireguardEnabled
    }

    func expectQueueAlive(_ after: String) async {
        var done = false
        Task { @MainActor in
            await store.selectRest(.direct, client: client)
            done = true
        }
        await waitFor("another switch works after \(after)") { done }
        await waitFor("queue is empty after \(after)") { store.networkOperationQueue.isEmpty }
    }
}

struct CoreRejected: LocalizedError { var errorDescription: String? { "core rejected" } }

@main
struct NetworkQueueTests {
    static func main() async {
        let only = CommandLine.arguments.dropFirst().first
        let tests: [(String, @MainActor () async -> Void)] = [
            ("edit", editWhileConnected),
            ("persisted", persistedBuild4Jobs),
            ("interrupted", interruptedJobStopsRestarting),
            ("reentrant", reentrantOperation),
            ("cancel", cancelledPageDoesNotStopRestart),
            ("cancelWaiting", cancelWhileWaiting),
            ("rollback", secondNodeRejectedKeepsFirst),
            ("rollbackOwn", rejectedNodeTurnsItsOwnSwitchBack),
            ("retry", retryWhileAnotherRuns),
            ("coldLaunch", coldLaunchReadsStatusFirst),
            ("login", loginOverlapsWireGuardApply),
            ("loginCancelled", cancelledLoginInLineDoesNotStart),
        ]
        for (name, test) in tests where only == nil || only == name {
            await test()
            print("PASS: \(name)")
        }
    }

    /// Edit, rename and delete all schedule a job without enabling. The new
    /// range needs a reconnect, which used to be queued behind itself.
    @MainActor static func editWhileConnected() async {
        let scene = Scene(wireGuardOn: true, nodes: [wireGuard("home")])
        let coordinator = WireGuardApplyCoordinator(timeoutSeconds: 2)
        for (label, nodes) in [("edit", [wireGuard("home", range: "10.99.0.0/16")]),
                               ("rename", [wireGuard("office", range: "10.98.0.0/16")]),
                               ("delete", [])] {
            CustomProxyStore.proxiesToReturn = nodes
            let starts = tunnel.startCalls
            coordinator.schedule(nodeName: "home", enableAfterSave: false, selectRest: false,
                                 profileStore: scene.profileStore, client: scene.client)
            await waitFor("\(label) finishes") { idle(coordinator) }
            expect(coordinator.failures.isEmpty, "\(label) succeeds: \(coordinator.failures)")
            expect(tunnel.startCalls == starts + 1, "\(label) reconnects once for the new range")
            expect(tunnel.isRunning, "VPN is up after \(label)")
            await scene.expectQueueAlive(label)
        }
    }

    /// Jobs left behind by build 4 (old JSON shape), three deep.
    @MainActor static func persistedBuild4Jobs() async {
        let scene = Scene(wireGuardOn: true, nodes: [wireGuard("home", range: "10.99.0.0/16")])
        try! NetworkRouting.AppliedTunnelSettings(exclusions: [], captureIPv6: false).encode()!
            .write(to: ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName)!)
        func job(_ id: String) -> String {
            #"{"id":"\#(id)","nodeName":"home","enableAfterSave":false,"selectRest":false,"previousWireGuardOn":true}"#
        }
        let old = #"{"pending":[\#(job("a")),\#(job("b"))],"failure":{"job":\#(job("c")),"message":"old failure"}}"#
        UserDefaults.standard.set(Data(old.utf8), forKey: WireGuardApplyCoordinator.storageKey)
        let coordinator = WireGuardApplyCoordinator(timeoutSeconds: 2)
        expect(coordinator.failures.map(\.message) == ["old failure"], "old failure is kept")
        coordinator.resume(profileStore: scene.profileStore, client: scene.client)
        await waitFor("old jobs drain") { idle(coordinator) }
        coordinator.retry(coordinator.failures[0])
        await waitFor("old failure retried") { coordinator.failures.isEmpty && idle(coordinator) }
        await scene.expectQueueAlive("old jobs")
        let again = WireGuardApplyCoordinator(timeoutSeconds: 2)
        again.resume(profileStore: scene.profileStore, client: scene.client)
        expect(again.progress == nil && again.failures.isEmpty, "nothing left for the next launch")
    }

    /// A job that never finished twice is offered for retry, not started again.
    @MainActor static func interruptedJobStopsRestarting() async {
        let scene = Scene(wireGuardOn: true, nodes: [wireGuard("home")])
        for launch in 1...3 {
            let coordinator = WireGuardApplyCoordinator(timeoutSeconds: 30)
            if launch == 1 {
                tunnel.applyGate = true
                coordinator.schedule(nodeName: "home", enableAfterSave: false, selectRest: false,
                                     profileStore: scene.profileStore, client: scene.client)
            } else {
                coordinator.resume(profileStore: scene.profileStore, client: scene.client)
            }
            if launch < 3 {
                await waitFor("launch \(launch) starts the job") { coordinator.progress != nil }
                // The app is killed here: nothing more is written.
            } else {
                expect(coordinator.progress == nil, "third launch does not start it again")
                expect(coordinator.failures.count == 1, "it can be retried by hand")
            }
        }
        tunnel.applyGate = false
        await waitFor("drain") { scene.store.networkOperationQueue.isEmpty }
    }

    @MainActor static func reentrantOperation() async {
        let scene = Scene(wireGuardOn: false, nodes: [])
        var reports: [String] = []
        NetworkStore.onReentrantOperation = { reports.append($0) }
        var finished = false
        Task { @MainActor in
            try? await scene.store.runExclusive(label: "outer") {
                await scene.store.selectRest(.direct, client: scene.client)
            }
            finished = true
        }
        await waitFor("an operation queued inside another one finishes") { finished }
        expect(reports.count == 1, "it is reported: \(reports)")
        expect(scene.store.selectedRest == .direct, "it ran")
        await scene.expectQueueAlive("a reentrant operation")
        expect(reports.count == 1, "normal operations are not reported")
    }

    /// Leaving the page cancels the caller during stop -> start.
    @MainActor static func cancelledPageDoesNotStopRestart() async {
        let scene = Scene(wireGuardOn: true, nodes: [wireGuard("home")])
        CustomProxyStore.proxiesToReturn = [wireGuard("home", range: "10.99.0.0/16")]
        scene.store.refreshWireGuardRoutes()
        tunnel.stopSeconds = 0.3
        let before = NetworkRouting.AppliedTunnelSettings(exclusions: [], captureIPv6: false)
        try! before.encode()!.write(to: ConfigStore.sharedFileURL(name: NetworkRouting.appliedRouteExclusionsFileName)!)
        let page = Task { @MainActor in
            await scene.store.reconcileRouteExclusions(previous: before, client: scene.client)
        }
        await waitFor("stop is issued") { tunnel.events.last == "stop" }
        page.cancel()
        let problem = await page.value
        expect(problem == nil, "no error: \(problem ?? "")")
        expect(tunnel.events == ["stop", "stopped", "start"], "stop, really stopped, start: \(tunnel.events)")
        expect(tunnel.isRunning, "VPN is up again")
    }

    @MainActor static func cancelWhileWaiting() async {
        let scene = Scene(wireGuardOn: false, nodes: [wireGuard("home")])
        var release = false
        let first = Task { @MainActor in
            try? await scene.store.runExclusive(label: "busy") {
                while !release { try? await Task.sleep(nanoseconds: 5_000_000) }
            }
        }
        await waitFor("first operation is busy") { scene.store.networkOperationQueue.count == 1 }
        let second = Task { @MainActor in
            await scene.store.applyWireGuardSave(nodeName: "home", enableAfterSave: true, selectRest: false,
                                                 profileStore: scene.profileStore, client: scene.client)
        }
        await waitFor("second waits") { scene.store.networkOperationQueue.count == 2 }
        second.cancel()
        try? await Task.sleep(nanoseconds: 20_000_000)
        release = true
        await first.value
        guard case .failure = await second.value else { expect(false, "given up while waiting"); return }
        expect(tunnel.events.isEmpty && !scene.store.wireguardEnabled, "the given-up operation never ran: \(tunnel.events)")
    }

    /// Two nodes added in a row; the core refuses the second one.
    @MainActor static func secondNodeRejectedKeepsFirst() async {
        let scene = Scene(wireGuardOn: false, nodes: [wireGuard("first")])
        let coordinator = WireGuardApplyCoordinator(timeoutSeconds: 5)
        // The second one waits at the core until its answer is prepared.
        tunnel.applyGate = true
        coordinator.schedule(nodeName: "first", enableAfterSave: true, selectRest: false,
                             profileStore: scene.profileStore, client: scene.client)
        coordinator.schedule(nodeName: "second", enableAfterSave: true, selectRest: false,
                             profileStore: scene.profileStore, client: scene.client)
        await waitFor("first is on") { scene.store.wireguardEnabled && tunnel.isRunning && tunnel.startCalls > 0 }
        tunnel.applyErrors = [CoreRejected()]
        tunnel.applyGate = false
        await waitFor("second fails") { coordinator.failures.count == 1 && idle(coordinator) }
        expect(coordinator.failures[0].job.nodeName == "second", "the second one failed")
        expect(scene.store.wireguardEnabled && scene.savedWireGuardOn(), "WireGuard stays on for the first node")
        coordinator.retry(coordinator.failures[0])
        await waitFor("retry works") { coordinator.failures.isEmpty && idle(coordinator) }
        expect(scene.savedWireGuardOn(), "still on after the retry")
    }

    @MainActor static func rejectedNodeTurnsItsOwnSwitchBack() async {
        let scene = Scene(wireGuardOn: false, nodes: [wireGuard("home", range: "0.0.0.0/0")])
        tunnel.applyErrors = [CoreRejected()]
        tunnel.startErrors = [CoreRejected()]
        let result = await scene.store.applyWireGuardSave(
            nodeName: "home", enableAfterSave: true, selectRest: false,
            profileStore: scene.profileStore, client: scene.client)
        guard case .failure = result else { expect(false, "rejected"); return }
        expect(!scene.store.wireguardEnabled && !scene.savedWireGuardOn(), "the switch it turned on is off again")
    }

    @MainActor static func retryWhileAnotherRuns() async {
        let scene = Scene(wireGuardOn: true, nodes: [wireGuard("a")])
        let coordinator = WireGuardApplyCoordinator(timeoutSeconds: 5)
        tunnel.applyErrors = [CoreRejected(), CoreRejected()]
        for name in ["a", "b"] {
            coordinator.schedule(nodeName: name, enableAfterSave: false, selectRest: false,
                                 profileStore: scene.profileStore, client: scene.client)
        }
        await waitFor("both failures are kept") { coordinator.failures.map(\.job.nodeName) == ["a", "b"] }
        await waitFor("idle") { idle(coordinator) }
        tunnel.applyGate = true
        coordinator.retry(coordinator.failures[0])
        await waitFor("a runs again") { coordinator.progress?.nodeName == "a" }
        coordinator.retry(coordinator.failures[0])
        expect(coordinator.failures.isEmpty, "retry reacts while another one runs")
        tunnel.applyGate = false
        await waitFor("both done") { idle(coordinator) }
        expect(coordinator.failures.isEmpty, "both applied")
    }

    /// The tunnel is up, but this process has not asked the system yet.
    @MainActor static func coldLaunchReadsStatusFirst() async {
        let scene = Scene(wireGuardOn: true, nodes: [wireGuard("home")])
        tunnel.hideStatusUntilRead()
        let result = await scene.store.applyWireGuardSave(
            nodeName: "home", enableAfterSave: false, selectRest: false,
            profileStore: scene.profileStore, client: scene.client)
        guard case .success = result else { expect(false, "applied: \(result)"); return }
        expect(tunnel.events.contains("apply"), "the running tunnel got the config")
        tunnel.hideStatusUntilRead(readFails: true)
        guard case .failure = await scene.store.applyWireGuardSave(
            nodeName: "home", enableAfterSave: false, selectRest: false,
            profileStore: scene.profileStore, client: scene.client) else {
            expect(false, "an unknown status is not reported as success"); return
        }
    }

    @MainActor static func loginFlow(_ settings: TailnetSettings) -> TailnetLoginFlow {
        var dependencies = TailnetLoginFlow.Dependencies.live
        dependencies.loadSettings = { settings }
        dependencies.openLoginWindow = { _, _ in NoopTailnetLoginWindow() }
        dependencies.pollInterval = 5_000_000
        return TailnetLoginFlow(dependencies: dependencies)
    }

    /// Login restarts the VPN while a WireGuard apply is talking to it.
    @MainActor static func loginOverlapsWireGuardApply() async {
        let scene = Scene(wireGuardOn: true, nodes: [wireGuard("home")])
        scene.client.meshResult = .success(ConcordMeshStatus(
            network: "tailscale", state: "needslogin",
            login: ConcordMeshLogin(state: "needslogin", url: "https://login.example/a/1"),
            name: "", exitNode: "", peers: []))
        tunnel.stopSeconds = 0.1
        tunnel.applyGate = true
        let apply = Task { @MainActor in
            await scene.store.applyWireGuardSave(nodeName: "home", enableAfterSave: false, selectRest: false,
                                                 profileStore: scene.profileStore, client: scene.client)
        }
        await waitFor("apply is talking to the tunnel") { tunnel.events == ["apply"] }
        let flow = loginFlow(TailnetSettings())
        flow.start(client: scene.client)
        try? await Task.sleep(nanoseconds: 150_000_000)
        expect(tunnel.events == ["apply"], "login waits for the apply: \(tunnel.events)")
        tunnel.applyGate = false
        guard case .success = await apply.value else { expect(false, "apply is not disturbed"); return }
        await waitFor("login asks the user") { flow.phase == .waitingAuthorization }
        expect(tunnel.events == ["apply", "stop", "stopped", "start"], "one restart: \(tunnel.events)")
        expect(scene.store.networkOperationQueue.isEmpty, "waiting for the user holds no place in the queue")
        await scene.expectQueueAlive("login is waiting for the user")
        flow.cancel()
    }

    @MainActor static func cancelledLoginInLineDoesNotStart() async {
        let scene = Scene(wireGuardOn: true, nodes: [], running: false)
        var release = false
        let busy = Task { @MainActor in
            try? await scene.store.runExclusive(label: "busy") {
                while !release { try? await Task.sleep(nanoseconds: 5_000_000) }
            }
        }
        let flow = loginFlow(TailnetSettings())
        flow.start(client: scene.client)
        await waitFor("login waits in line") { scene.store.networkOperationQueue.count == 2 }
        flow.cancel()
        release = true
        await busy.value
        await waitFor("queue drains") { scene.store.networkOperationQueue.isEmpty }
        expect(tunnel.startCalls == 0, "a cancelled login does not turn the VPN on")
    }
}
