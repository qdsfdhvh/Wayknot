import Foundation

// A restore that is killed, disturbed or fed something bad must leave the
// complete old or the complete new data (see tools/test_restore_safety.py).

/// Stands in for the VPN: remembers what a start would have read.
@MainActor
final class FakeTunnel: NetworkTunnelControl {
    nonisolated(unsafe) static let shared = MainActor.assumeIsolated { FakeTunnel() }
    var isRunning = false
    var isLiveMode = true
    var userStopGeneration = 0
    var starts = 0, stops = 0, applies = 0
    var configAtStart = "", switchesAtStart = ""
    var onStart: (() async throws -> Void)?
    /// Called in the middle of a hot apply.
    var onApply: (() async throws -> Void)?
    func start() async throws {
        starts += 1
        configAtStart = (try? String(contentsOf: container.appendingPathComponent("config.yaml"), encoding: .utf8)) ?? ""
        switchesAtStart = (try? String(contentsOf: container.appendingPathComponent("routing-switches.json"), encoding: .utf8)) ?? ""
        try await onStart?()
        isRunning = true
    }
    func stop() async { userStopGeneration += 1; isRunning = false }
    func stopForReconnect(willRestart: Bool) async { stops += 1; isRunning = false }
    func applyConfig() async throws { applies += 1; try await onApply?() }
    func patchMode(_ mode: String) async throws {}
}

private func file(_ path: String) -> String {
    (try? String(contentsOf: container.appendingPathComponent(path), encoding: .utf8)) ?? "(missing)"
}

@MainActor
private func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

/// Everything that must come from one side: all "1" (backup) or all "2".
@MainActor
private func sides(_ app: App) -> String {
    let checks: [(String, Bool, Bool)] = [
        ("subscriptions", app.profileStore.profiles.first?.name == "Main 1", app.profileStore.profiles.first?.name == "Main 2"),
        ("subscription file", file("profiles/\(firstID.uuidString).yaml").contains("variant 1"), file("profiles/\(firstID.uuidString).yaml").contains("variant 2")),
        ("config.yaml", file("config.yaml").contains("node-1"), file("config.yaml").contains("node-2")),
        ("nodes", CustomProxyStore().proxies.first?.server == "198.51.100.1", CustomProxyStore().proxies.first?.server == "198.51.100.2"),
        ("rules", AddedRulesStore().rules.contains("DOMAIN,one.example.org,DIRECT"), AddedRulesStore().rules == ["DOMAIN,changed.example.org,PROXY"]),
        ("tailscale", TailnetSettings.load().hostname == "phone-1", TailnetSettings.load().hostname == "phone-2"),
        ("filters", file("named-filters.json").contains("filter 1"), file("named-filters.json").contains("filter 2")),
        ("switches", NetworkStore.shared.state(for: .wireguard).isEnabled, !NetworkStore.shared.state(for: .wireguard).isEnabled),
        ("settings", app.settings.mixedPort == 7891, app.settings.mixedPort == 7892),
        ("home cards", defaults.string(forKey: "ConcordiOS.dashboard.order") == "speed,traffic,stats", defaults.string(forKey: "ConcordiOS.dashboard.order") == "stats,speed"),
    ]
    return checks.allSatisfy(\.1) ? "new" : checks.allSatisfy(\.2) ? "old"
        : "MIXED " + checks.map { "\($0.0)=\($0.1 ? "1" : $0.2 ? "2" : "?")" }.joined(separator: " ")
}

@MainActor
func safety(_ arguments: [String]) async throws {
    let url = arguments.count > 1 ? URL(fileURLWithPath: arguments[1]) : container
    let strategy: BackupStore.RestoreStrategy = arguments.last == "compatible" ? .compatible : .override
    switch arguments[0] {
    case "prepare":
        let app = App()
        await fill(app, 1)
        try FileManager.default.copyItem(at: try await app.export(), to: url)
        await fill(app, 2)
        _ = testDefaults.synchronize()
    case "restore":
        let app = App()
        await sleep(0.02)
        print("READY"); fflush(stdout)
        print(try await app.restore(url, strategy))
        _exit(0)
    case "recover-app":
        print(RestoreJournal.recover(container: container, preferences: true, wait: 3))
        _exit(0)
    case "recover-extension":
        print(RestoreJournal.recover(container: container, preferences: false, wait: 3))
        _exit(0)
    case "launch", "open":
        if arguments[0] == "launch" {
            let recovery = RestoreJournal.recover(container: container, preferences: true, wait: 3)
            check(recovery == .clean || recovery == .rolledBack, "recovery: \(recovery)")
        }
        let app = App()
        await sleep(0.02)
        print(sides(app))
        _ = testDefaults.synchronize()
        _exit(0)
    case "hold":
        // A restore that is running right now, seen from another process.
        let journal = try RestoreJournal.begin(container: container, items: RestoreJournal.items, newBytes: 0)
        print("HOLDING"); fflush(stdout)
        _ = readLine()
        check(journal.rollBack(), "roll back")
    case "race-switch": try await raceSwitch(url)
    case "race-update": try await raceUpdate(url, server: arguments[2])
    case "race-queue": try await raceQueue(url)
    case "refuse": try await refuse(url, strategy)
    case "space": try await space(url)
    case "no-database": try await noDatabase(url)
    case "deletions": try await deletions(url)
    case "never-restored": try neverRestored()
    case "no-restore": try await noRestore(url, server: arguments[2])
    default: try await leftovers()
    }
}

/// A Tailscale switch is being applied and fails while a restore begins.
@MainActor
private func raceSwitch(_ zip: URL) async throws {
    let app = App(), client = ConcordClient(), tunnel = FakeTunnel.shared
    await fill(app, 2)
    tunnel.isRunning = true
    struct Rejected: LocalizedError { var errorDescription: String? { "rejected" } }
    tunnel.onStart = {
        tunnel.onStart = nil
        await sleep(0.6)
        throw Rejected()
    }
    let change = Task { await NetworkStore.shared.setEnabled(true, for: .tailscale, client: client) }
    await sleep(0.2)
    let summary = try await app.backup.restore(BackupStore.load(zip), strategy: .override, stores: app.stores(client))
    print("summary:", summary)
    let failed = await change.value
    check(failed.failureMessage != nil, "the switch failed: \(failed)")
    await sleep(0.8)
    check(sides(app) == "new", "a failing switch must not bring old data back: \(sides(app))")
    print("PASS: a failing switch does not undo a restore")
}

/// A subscription is being downloaded while a restore runs.
@MainActor
private func raceUpdate(_ zip: URL, server: String) async throws {
    let app = App()
    await fill(app, 2)
    var profiles = app.profiles()
    for index in profiles.indices {
        profiles[index].isActive = profiles[index].id == firstID
        if profiles[index].id == firstID {
            profiles[index].urlString = server
            profiles[index].autoUpdate = true
        }
    }
    defaults.set(try JSONEncoder().encode(profiles), forKey: "ConcordiOS.profiles.v1")
    app.writeShared()
    app.profileStore.globalAutoUpdateEnabled = true
    let update = Task { await app.profileStore.updateDueProfiles() }
    await sleep(0.3)
    _ = try await app.restore(zip, .override)
    check(sides(app) == "new", "restored: \(sides(app))")
    await update.value
    await sleep(0.3)
    app.profileStore.reload()
    check(sides(app) == "new", "a finished download must not bring old data back: \(sides(app))")
    check(!file("config.yaml").contains("downloaded"), "the download is dropped")
    print("PASS: a running update does not undo a restore")
}

/// Work queued before, during and after; one reconnect; no deadlock.
@MainActor
private func raceQueue(_ zip: URL) async throws {
    var reentrant: [String] = []
    NetworkStore.onReentrantOperation = { reentrant.append($0) }
    let app = App(), client = ConcordClient(), tunnel = FakeTunnel.shared, network = NetworkStore.shared
    await fill(app, 2)
    tunnel.isRunning = true
    let backup = try BackupStore.load(zip)
    tunnel.onApply = { await sleep(0.2) }
    let before = Task { await network.setEnabled(true, for: .proxy, client: client) }
    await sleep(0.02)
    let restore = Task { try await app.backup.restore(backup, strategy: .override, stores: app.stores(client)) }
    await sleep(0.02)
    check(network.networkOperationQueue.count == 2, "the restore waits its turn: \(network.networkOperationQueue)")
    let job = Task {
        await network.applyWireGuardSave(nodeName: "of the old data", enableAfterSave: true, selectRest: true,
                                         profileStore: app.profileStore, client: client)
    }
    let rest = Task { await network.selectRest(.network(.proxy), client: client) }
    _ = await before.value
    let starts = tunnel.starts, stops = tunnel.stops
    let summary = try await restore.value
    check(tunnel.starts - starts == 1 && tunnel.stops - stops == 1, "one reconnect: \(tunnel.starts - starts)/\(tunnel.stops - stops)")
    check(tunnel.configAtStart.contains("node-1"), "the VPN starts with the restored subscription")
    guard case .failure = await job.value else { check(false, "a job about the old data is dropped"); return }
    await rest.value
    check(file("routing-switches.json") == tunnel.switchesAtStart, "a choice from the old data is dropped")
    check(sides(app) == "new" && tunnel.isRunning, "restored and connected: \(sides(app)) \(summary)")
    check(reentrant.isEmpty, "nothing queues inside the restore: \(reentrant)")
    // The queue still works, and a VPN that is off stays off.
    _ = await network.setEnabled(false, for: .proxy, client: client)
    tunnel.isRunning = false
    let off = tunnel.starts
    _ = try await app.backup.restore(backup, strategy: .compatible, stores: app.stores(client))
    check(!tunnel.isRunning && tunnel.starts == off, "a restore never turns the VPN on")
    // A VPN that does not come back does not undo the data.
    tunnel.isRunning = true
    tunnel.onStart = { throw NSError(domain: "test", code: 1) }
    let failed = try await app.backup.restore(backup, strategy: .override, stores: app.stores(client))
    check(failed.contains("VPN 没有重新连上") && sides(app) == "new", "said so: \(failed)")
    print("PASS: one reconnect, queued work, no deadlock")
}

@MainActor
private func refuse(_ zip: URL, _ strategy: BackupStore.RestoreStrategy) async throws {
    let app = App()
    await fill(app, 2)
    let before = snapshot()
    var message: String?
    do { _ = try await app.restore(zip, strategy) } catch { message = error.localizedDescription }
    let changed = differences(before, snapshot(), byBytes: true)
    check(message != nil && changed.isEmpty, "\(zip.lastPathComponent) must be refused before a change: \(message ?? "accepted"), changed \(changed)")
    check(message!.contains("未做任何改动"), "it says so: \(message!)")
    print("PASS: \(zip.lastPathComponent) refused: \(message!)")
}

@MainActor
private func space(_ zip: URL) async throws {
    RestoreJournal.freeBytes = { _ in 1 << 20 }
    try await refuse(zip, .override)
    // Full halfway: many stores do not report a failed write.
    let app = App()
    await fill(app, 2)
    let before = snapshot()
    var calls = 0
    RestoreJournal.freeBytes = { _ in calls += 1; return calls == 1 ? 1 << 40 : 1 << 10 }
    var failed = false
    do { _ = try await app.restore(zip, .override) } catch { failed = true }
    await sleep(0.3)
    let changed = differences(before, snapshot())
    check(failed && changed.isEmpty, "a disk that fills up undoes the restore: \(changed)")
    print("PASS: not enough space")
}

@MainActor
private func noDatabase(_ zip: URL) async throws {
    let app = App()
    for strategy in BackupStore.RestoreStrategy.allCases {
        await fill(app, 2)
        let summary = try await app.restore(zip, strategy)
        check(app.profiles().map(\.name) == ["Main 2", "Second"], "\(strategy.rawValue): subscriptions stay: \(app.profiles().map(\.name))")
        check(CustomProxyStore().proxies.first?.server == "198.51.100.2" && CustomProxyStore().rawProxies.count == 1, "\(strategy.rawValue): nodes stay")
        check(AddedRulesStore().rules == ["DOMAIN,changed.example.org,PROXY"], "\(strategy.rawValue): rules stay")
        check(!MitmScriptStore().scripts.isEmpty && file("config.yaml").contains("node-2"), "\(strategy.rawValue): scripts and config stay")
        check(app.settings.mixedPort == 7890, "\(strategy.rawValue): settings are restored")
        check(summary.contains("没有订阅、节点和规则"), "\(strategy.rawValue): it says so: \(summary)")
        var refused = false
        do { _ = try await app.restore(zip, strategy, scope: .profilesOnly) } catch { refused = true }
        check(refused, "\(strategy.rawValue): nothing to restore without settings")
    }
    check(BackupStore.deletions(by: try BackupStore.load(zip), scope: .all).isEmpty, "nothing to list")
    print("PASS: a backup without a database keeps subscriptions, nodes and rules")
}

/// The list the page shows is what a replacing restore deletes.
@MainActor
private func deletions(_ zip: URL) async throws {
    let app = App()
    await fill(app, 2)
    var profiles = app.profiles()
    let mine = UUID()
    profiles.append(Profile(id: mine, name: "Mine", kind: .file))
    defaults.set(try JSONEncoder().encode(profiles), forKey: "ConcordiOS.profiles.v1")
    app.profileStore.reload()
    let nodes = CustomProxyStore()
    nodes.proxies.append(CustomProxy(id: "mine", name: "my node", type: "ss", server: "192.0.2.77", port: 1))
    try nodes.save()
    MitmScriptStore().save(MitmScript(id: "mine", label: "my script", url: nil, lastUpdateTime: Date(), order: 1), content: "1")
    write("mitm-modules/modules.json", String(decoding: try JSONEncoder().encode([MitmModule(
        id: "mine", name: "my module", description: "", url: nil, enabled: false, order: 0, arguments: [:], resources: [:],
        system: nil, declaredScripts: 0, scripts: 0, asksConsent: false, accepted: nil, lastUpdateTime: Date())]), as: UTF8.self))
    app.modules.reload()
    let backup = try BackupStore.load(zip)
    let before = snapshot()
    let list = BackupStore.deletions(by: backup, scope: .all)
    check(differences(before, snapshot(), byBytes: true).isEmpty, "looking changes nothing")
    let expected: [BackupStore.Deletion] = [
        .init(kind: .profiles, names: ["Mine"]), .init(kind: .nodes, names: ["my node", "raw-2"]),
        .init(kind: .rules, names: ["DOMAIN,changed.example.org,PROXY"]),
        .init(kind: .scripts, names: ["my script"]), .init(kind: .modules, names: ["my module"])]
    check(list == expected, "the list: \(list)")
    _ = try await app.backup.restore(backup, strategy: .override, stores: app.stores())
    let left = app.profiles().map(\.name) + CustomProxyStore().proxies.map(\.name) + AddedRulesStore().rules
        + MitmScriptStore().scripts.map(\.label) + app.modules.modules.map(\.name)
    check(Set(list.flatMap(\.names)).isDisjoint(with: left), "they are gone: \(left)")
    check(BackupStore.deletions(by: backup, scope: .all).isEmpty, "nothing left to delete: \(BackupStore.deletions(by: backup, scope: .all))")
    print("PASS: the list of deletions")
}

@MainActor
private func leftovers() async throws {
    let files = FileManager.default, temporary = files.testTemporary
    let id = UUID().uuidString
    defaults.set("my-phone.zip", forKey: "ConcordiOS.webdav.fileName")
    let ours = ["restore-undo-\(id)/custom-proxies.json", "flclash-restore-\(id).sqlite", "Wayknot_backup_2026-01-02.zip",
                "FlClash_backup_2026-01-02.zip", "backup.zip", "my-phone.zip"]
    let others = ["holiday.zip", "restore-undo-notes.txt", "Wayknot_backup_final.zip", "app-Inbox/new.conf", "logs.txt"]
    for name in ours + others {
        let url = temporary.appendingPathComponent(name)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }
    // What a killed atomic write leaves in the App Group.
    let unfinished = ["custom-proxies.json.sb-1a2b3c4d-AbC123", ".dat.nosync0a1b.AbC123"]
    let notOurs = ["notes.json.sb-1a2b3c4d-AbC123", "custom-proxies.json.sb-old"]
    for name in unfinished + notOurs + [String]() {
        write(name, "key")
        try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90)], ofItemAtPath: container.appendingPathComponent(name).path)
    }
    write("mesh.json.sb-1a2b3c4d-AbC123", "being written")
    check(RestoreJournal.recover(container: container, preferences: true, wait: 0) == .clean, "clean")
    for name in unfinished { check(!files.fileExists(atPath: container.appendingPathComponent(name).path), "\(name) is left") }
    for name in notOurs + ["mesh.json.sb-1a2b3c4d-AbC123"] {
        check(files.fileExists(atPath: container.appendingPathComponent(name).path), "\(name) must stay")
        try files.removeItem(at: container.appendingPathComponent(name))
    }
    let shared = try BackupFiles.write(Data("key".utf8), name: "Wayknot_backup_2026-01-03.zip")
    let kept = try BackupFiles.write(Data("key".utf8), name: "download.zip")
    BackupFiles.remove(shared)
    check(!files.fileExists(atPath: shared.path) && files.fileExists(atPath: kept.path), "removed after use, alone")
    BackupFiles.remove(temporary.appendingPathComponent("holiday.zip"))
    BackupFiles.cleanLeftovers()
    check(!files.fileExists(atPath: kept.path), "the folder is emptied at launch")
    for name in ours { check(!files.fileExists(atPath: temporary.appendingPathComponent(name).path), "\(name) is left") }
    for name in others { check(files.fileExists(atPath: temporary.appendingPathComponent(name).path), "\(name) is not ours") }
    BackupFiles.remove(temporary.appendingPathComponent("app-Inbox/new.conf"))
    check(!files.fileExists(atPath: temporary.appendingPathComponent("app-Inbox/new.conf").path), "the picker's copy goes after use")
    // Nothing of a restore or an export stays behind.
    let app = App()
    await fill(app, 2)
    let zip = try await app.export()
    _ = try await app.restore(zip, .override)
    let left = (files.subpaths(atPath: temporary.path) ?? []).filter { $0.contains("sqlite") || $0.hasPrefix("restore-undo-") && !others.contains($0) }
    check(left.isEmpty && !files.fileExists(atPath: container.appendingPathComponent("restore-journal").path), "left behind: \(left)")
    print("PASS: temporary files")
}

/// A phone that never restored a backup, also one that comes from a build
/// without the journal: nothing about its files may keep the app or the VPN
/// from starting, and the check changes nothing.
@MainActor
private func neverRestored() throws {
    let files = FileManager.default
    let journal = container.appendingPathComponent("restore-journal")
    let lock = container.appendingPathComponent("restore-journal.lock")
    func mode(_ url: URL, _ mode: Int) { try! files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path) }
    func starts(_ what: String, at place: URL = container) {
        for app in [false, true] {
            let began = Date()
            let outcome = RestoreJournal.recover(container: place, preferences: app, wait: 5)
            check(outcome == .clean, "\(what), \(app ? "app" : "extension"): \(outcome)")
            check(Date().timeIntervalSince(began) < 1, "\(what), \(app ? "app" : "extension"): no waiting")
        }
    }
    let before = snapshot()
    check(!files.fileExists(atPath: journal.path) && !files.fileExists(atPath: lock.path), "no trace of a restore")
    starts("data of an earlier build")
    check(differences(before, snapshot(), byBytes: true).isEmpty, "the check changes nothing")
    check(!files.fileExists(atPath: journal.path) && !files.fileExists(atPath: lock.path), "and leaves no trace")
    starts("no folder at all", at: container.appendingPathComponent("missing"))

    // Like a phone that was not unlocked yet: names can be seen, contents cannot be read.
    let data = (files.subpaths(atPath: container.path) ?? []).map { container.appendingPathComponent($0) }
        .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    check(data.count > 5, "there is data")
    data.forEach { mode($0, 0) }
    starts("unreadable files")
    data.forEach { mode($0, 0o600) }
    mode(container, 0o555)
    starts("a folder that cannot be written")
    mode(container, 0)
    starts("a folder that cannot be read")
    mode(container, 0o755)

    // A copy without the marker is a restore that never began or was finished.
    write("restore-journal/old/config.yaml", "stale")
    write("restore-journal/active.new", "")
    mode(journal, 0)
    starts("an unreadable leftover copy")
    if files.fileExists(atPath: journal.path) { mode(journal, 0o755) }
    write("restore-journal/old/config.yaml", "stale")
    check(RestoreJournal.recover(container: container, preferences: false, wait: 5) == .clean
          && files.fileExists(atPath: journal.path), "the extension starts and leaves the copy alone")
    let held = open(lock.path, O_CREAT | O_RDWR, 0o600)
    check(held >= 0 && flock(held, LOCK_EX | LOCK_NB) == 0, "lock")
    starts("a lock without a marker")
    close(held)
    starts("a leftover copy")
    check(!files.fileExists(atPath: journal.path), "the app removes the copy")
    write("restore-journal.lock", "garbage")
    starts("a damaged lock file")
    check(differences(before, snapshot(), byBytes: true).filter { !$0.contains("restore-journal") }.isEmpty, "the data is the same")

    // Only a restore writes the marker, and never empty (it is renamed into
    // place). Should it be damaged, the app offers a way out and the VPN works again.
    for marker in ["", "garbage"] {
        write("restore-journal/active", marker)
        for app in [false, true] {
            guard case .rolledBack = RestoreJournal.recover(container: container, preferences: app, wait: 0) else { continue }
            check(false, "a damaged marker proves nothing")
        }
        RestoreJournal.giveUp(container: container)
        starts("after keeping the data")
    }
    check(differences(before, snapshot(), byBytes: true).filter { !$0.contains("restore-journal") }.isEmpty, "the data is still the same")
    print("PASS: a phone that never restored always starts")
}

/// Without a restore nothing may be dropped; after one, new work counts again.
@MainActor
private func noRestore(_ zip: URL, server: String) async throws {
    let app = App(), client = ConcordClient(), tunnel = FakeTunnel.shared, network = NetworkStore.shared
    await fill(app, 2)
    let backup = try BackupStore.load(zip)
    tunnel.onApply = { await sleep(0.05) }
    for round in ["never restored", "after a restore"] {
        if round == "after a restore" {
            _ = try await app.backup.restore(backup, strategy: .override, stores: app.stores(client))
        }
        tunnel.isRunning = true
        var profiles = app.profiles()
        for index in profiles.indices {
            profiles[index].isActive = profiles[index].id == firstID
            if profiles[index].id == firstID { profiles[index].urlString = server }
        }
        defaults.set(try JSONEncoder().encode(profiles), forKey: "ConcordiOS.profiles.v1")
        app.profileStore.reload()
        // All at once: they wait for each other in the queue, or for the server.
        _ = await network.setEnabled(false, for: .wireguard, client: client)
        let update = Task { await app.profileStore.updateAll() }
        let on = Task { await network.setEnabled(true, for: .proxy, client: client) }
        let save = Task {
            await network.applyWireGuardSave(nodeName: "link.example.org", enableAfterSave: true, selectRest: false,
                                             profileStore: app.profileStore, client: client)
        }
        let rest = Task { await network.selectRest(.direct, client: client) }
        let switched = await on.value, saved = await save.value
        await rest.value
        await update.value
        check(switched.failureMessage == nil && network.state(for: .proxy).isEnabled, "\(round): the switch: \(switched)")
        guard case .success = saved else { check(false, "\(round): WireGuard is saved: \(saved)"); return }
        check(network.state(for: .wireguard).isEnabled, "\(round): WireGuard is on")
        check(file("routing-switches.json").contains("direct"), "\(round): the choice counts: \(file("routing-switches.json"))")
        check(file("profiles/\(firstID.uuidString).yaml").contains("downloaded") && file("config.yaml").contains("downloaded"),
              "\(round): the download is stored: \(app.profileStore.lastError ?? "-")")
        // The Tailscale switch, on and off, as after a sign-in.
        for wanted in [true, false] {
            let result = await network.setEnabled(wanted, for: .tailscale, client: client)
            check(result.failureMessage == nil && network.state(for: .tailscale).isEnabled == wanted, "\(round): Tailscale \(wanted): \(result)")
        }
    }
    print("PASS: without a restore nothing is dropped")
}
