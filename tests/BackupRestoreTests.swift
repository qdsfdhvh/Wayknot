import Foundation

// Runs the app's real backup and restore code against a throwaway App Group
// folder and a throwaway home (see tools/test_backup_restore.py).

func formatCumulativeUptime(seconds: Int64) -> String { "\(seconds)" }
enum IPLookupDiagnostics {
    static func record(_ message: String) {}
    static func recordError(source: String, error: Error) {}
    static func lastDiagnosticText() -> String? { nil }
}
enum FileImportDiagnostics { static func lastDiagnosticText() -> String? { nil } }
enum ServiceSheetDiagnostics { static func record(_ message: String) {}; static func lastDiagnosticText() -> String? { nil } }

extension FileManager {
    /// Stands in for the App Group folder, which on a Mac would be a real one.
    func testContainer(group: String) -> URL? { URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEST_CONTAINER"]!) }
    /// The system does not let a test choose this folder, and other runs use it.
    var testTemporary: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!) }
}

let container = ConfigStore.sharedContainerURL!
let defaults = testDefaults

/// The app's preferences for one test process (test_backup_restore.py puts it
/// in place of UserDefaults.standard). Kept in the file TEST_PREFERENCES names,
/// if any: after every change, or, like the system may do it, only on
/// `synchronize` (TEST_LAZY).
let testDefaults: UserDefaults = MemoryDefaults(suiteName: "wayknot-backup-tests")!
final class MemoryDefaults: UserDefaults {
    private static let file = ProcessInfo.processInfo.environment["TEST_PREFERENCES"].map { URL(fileURLWithPath: $0) }
    private static let lazy = ProcessInfo.processInfo.environment["TEST_LAZY"] != nil
    private var storage: [String: Any] = MemoryDefaults.file.flatMap { try? Data(contentsOf: $0) }
        .flatMap { (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any] } ?? [:]
    private let lock = NSLock()
    private func save() {
        guard let file = Self.file else { return }
        try! PropertyListSerialization.data(fromPropertyList: storage, format: .binary, options: 0).write(to: file, options: .atomic)
    }
    override func synchronize() -> Bool { lock.withLock { save() }; return true }
    private var values: [String: Any] { lock.withLock { storage } }
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { storage[key] = value; if !Self.lazy { save() } } }
    override func set(_ value: Bool, forKey key: String) { set(NSNumber(value: value) as Any?, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(NSNumber(value: value) as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(NSNumber(value: value) as Any?, forKey: key) }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func array(forKey key: String) -> [Any]? { values[key] as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func bool(forKey key: String) -> Bool { (values[key] as? NSNumber)?.boolValue ?? false }
    override func integer(forKey key: String) -> Int { (values[key] as? NSNumber)?.intValue ?? 0 }
    override func double(forKey key: String) -> Double { (values[key] as? NSNumber)?.doubleValue ?? 0 }
    override func dictionaryRepresentation() -> [String: Any] { values }
}
let firstID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
let secondID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

func check(_ ok: Bool, _ message: String) {
    if !ok { print("FAIL: \(message)"); exit(1) }
}

func write(_ path: String, _ text: String) {
    let url = container.appendingPathComponent(path)
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
}

/// Every byte the app stores: files in the container, and the preferences.
func snapshot() -> [String: Data] {
    var out: [String: Data] = [:]
    for path in FileManager.default.subpaths(atPath: container.path)! where !path.contains(".sb-") && path != RestoreJournal.lockName {  // a write in progress
        let url = container.appendingPathComponent(path)
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        out[path + (isDirectory.boolValue ? "/" : "")] = isDirectory.boolValue ? Data() : try! Data(contentsOf: url)
    }
    for (key, value) in defaults.dictionaryRepresentation()
    where key.hasPrefix("ConcordiOS.") || key.hasPrefix("concord.") {
        out["defaults:" + key] = try! PropertyListSerialization.data(fromPropertyList: [value], format: .xml, options: 0)
    }
    return out
}

/// JSON compares by content: encoders write keys in any order.
func content(_ data: Data) -> NSObject {
    if let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? NSObject { return json }
    if let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any], let first = list.first {
        if let blob = first as? Data { return content(blob) }
        return first as! NSObject
    }
    return data as NSData
}

func show(_ data: Data?) -> String {
    guard let data else { return "(missing)" }
    return String("\(content(data))".replacingOccurrences(of: "\n", with: " ").prefix(260))
}

@MainActor
struct App {
    let settings = SettingsStore()
    let profileStore = ProfileStore(client: ConcordClient())
    let modules = MitmModuleStore()
    let theme = ThemeStore.shared
    let proxyStyle = ProxyStyleStore()
    let backup = BackupStore()

    init() {
        AppCore.profileStore = profileStore
        FakeTunnel.shared.onStart = nil
    }

    /// What activating the subscription writes for the next VPN start.
    func writeShared() {
        profileStore.reload()
        modules.reload()
        _ = try! profileStore.writeSharedConfigForRestore()
        modules.writeMergedFileForRestore()
        NetworkStore.shared.refresh()
    }

    func profiles() -> [Profile] {
        (defaults.data(forKey: "ConcordiOS.profiles.v1"))
            .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
    }

    func export() async throws -> URL {
        let account = WebDAVAccount(url: "https://dav.example.org/", username: "tester", password: "dav-pass", fileName: "backup.zip")
        let context = FlClashExportContext.current(
            profiles: profiles(), settings: settings, theme: theme, proxyStyle: proxyStyle, webdav: account,
            restoreStrategy: backup.restoreStrategy, mitmModuleStore: modules)!
        // createFlClashBackup without its fixed file name in the shared
        // temporary folder: the tests run side by side.
        let url = container.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).zip")
        try ZipArchive.create(entries: FlClashExport.buildEntries(context: context)).write(to: url)
        return url
    }

    func restore(_ url: URL, _ strategy: BackupStore.RestoreStrategy, scope: BackupStore.RestoreScope = .all) async throws -> String {
        try await backup.restore(BackupStore.load(url), scope: scope, strategy: strategy, stores: stores())
    }

    func stores(_ client: ConcordClient? = nil) -> BackupStore.Stores {
        BackupStore.Stores(settings: settings, theme: theme, proxyStyle: proxyStyle, modules: modules, client: client)
    }
}

/// Fictional data. `variant` 1 is what the backup holds, 2 what the user has
/// changed it to afterwards.
@MainActor
func fill(_ app: App, _ variant: Int) async {
    let first = variant == 1
    func profile(_ id: UUID, _ name: String, _ active: Bool) -> Profile {
        Profile(id: id, name: name, kind: id == firstID ? .url : .file,
                urlString: id == firstID ? "https://sub\(variant).example.org/link" : nil,
                fileName: id == firstID ? nil : "local.yaml",
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000), isActive: active,
                note: first ? "a note" : nil, autoUpdate: first, autoUpdateIntervalMinutes: first ? 720 : nil,
                subscriptionInfo: first ? SubscriptionInfo(upload: 1, download: 2, total: 3, expire: 4) : nil,
                exitTargets: first ? ["Streaming": "PROXY"] : [:])
    }
    defaults.set(try! JSONEncoder().encode([profile(firstID, "Main \(variant)", first), profile(secondID, "Second", !first)]),
                 forKey: "ConcordiOS.profiles.v1")
    for id in [firstID, secondID] {
        write("profiles/\(id.uuidString).yaml", """
        # variant \(variant)
        proxies:
          - {name: node-\(variant), type: ss, server: 192.0.2.\(variant), port: 8388, cipher: aes-128-gcm, password: p}
        proxy-groups:
          - {name: PROXY, type: select, proxies: [node-\(variant)]}
        rules:
          - DOMAIN-SUFFIX,v\(variant).example.org,PROXY
          - MATCH,PROXY

        """)
    }
    let nodes = CustomProxyStore()
    var wireGuard = CustomProxy(id: "wg-1", name: "link.example.org", type: "wireguard", server: "198.51.100.\(variant)", port: 51820)
    wireGuard.wgPrivateKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
    wireGuard.wgPublicKey = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA="
    wireGuard.wgIp = "203.0.113.\(variant)/32"
    wireGuard.wgAllowedIps = ["10.\(variant).0.0/16"]
    wireGuard.wgDns = ["192.0.2.53"]
    wireGuard.wgMtu = 1400
    wireGuard.wgPersistentKeepalive = 25
    wireGuard.udp = true
    nodes.proxies = [wireGuard]
    if first { nodes.proxies.append(CustomProxy(id: "ss-1", name: "extra", type: "ss", server: "192.0.2.9", port: 8388, password: "p", cipher: "aes-128-gcm")) }
    nodes.rawProxies = [.object(["name": .string("raw-\(variant)"), "type": .string("ss"), "server": .string("192.0.2.8"), "port": .int(1), "odd-key": .bool(true)])]
    nodes.filterOverrides = first ? ["PROXY": "node"] : [:]
    try! nodes.save()

    let rules = AddedRulesStore()
    rules.rules = first ? ["DOMAIN,one.example.org,DIRECT", "IP-CIDR,192.0.2.0/24,PROXY,no-resolve", "DOMAIN-SUFFIX,example.net,REJECT"] : ["DOMAIN,changed.example.org,PROXY"]
    rules.disabledRules = first ? ["DOMAIN,off.example.org,DIRECT", "DOMAIN,off2.example.org,DIRECT"] : []
    rules.save()

    let extend = ExtendConfigStore()
    var extra = ExtendSettings()
    extra.profileRules = ["DOMAIN,extra\(variant).example.org,DIRECT"]
    extra.matchTarget = first ? "PROXY" : "DIRECT"
    extend.update(extra, for: firstID)

    let script = MitmScript(id: "script-1", label: "Script", url: nil, lastUpdateTime: Date(timeIntervalSince1970: 1_700_000_000), order: 0)
    MitmScriptStore().save(script, content: "// script \(variant)")

    app.settings.dnsNameserver = "192.0.2.\(50 + variant)"
    app.settings.dnsFallback = first ? ["192.0.2.60"] : []
    app.settings.dnsSourcePreference = first ? "app" : "auto"
    app.settings.mixedPort = 7890 + variant
    app.settings.autoUpdateProfiles = first
    app.settings.excludeLocalNetworks = first
    app.settings.save()
    OverrideStore.shared.replaceScope(scope: nil, values: ["dns": ["ipv6": .bool(first)]])
    OverrideStore.shared.replaceScope(scope: firstID.uuidString, values: ["dns": ["cache-max-size": .int(Int64(100 * variant))]])
    write("hosts.json", "{\"h\(variant).example.org\":\"192.0.2.\(variant)\"}")

    var tailscale = TailnetSettings()
    tailscale.enable = first
    tailscale.hostname = "phone-\(variant)"
    tailscale.controlURL = "https://control\(variant).example.org"
    tailscale.acceptRoutes = first
    tailscale.exitNode = first ? "100.64.0.9" : ""
    tailscale.allowLAN = first
    tailscale.dialerProxy = first ? "PROXY" : ""
    try! tailscale.save()
    write("routing-switches.json", first
        ? #"{"proxy":true,"wireguard":true,"wireguardRoutes":[{"name":"link.example.org","allowedIPs":["10.1.0.0/16"],"claims":["10.1.0.0/16"]}],"rest":"direct"}"#
        : #"{"proxy":false,"wireguard":false,"wireguardRoutes":[],"rest":"proxy"}"#)

    for (key, value) in ["url": "https://dav.example.org/", "username": "tester", "password": "dav-pass", "fileName": "backup.zip"] {
        defaults.set(value, forKey: "ConcordiOS.webdav.\(key)")
    }
    // Home cards.
    defaults.set(first ? "speed,traffic,stats" : "stats,speed", forKey: "ConcordiOS.dashboard.order")
    for card in ["speed", "stats", "memory", "usage", "today", "traffic", "intranet"] {
        defaults.set((card != "memory") == first, forKey: "ConcordiOS.dashboard.show.\(card)")
    }
    // Other things only this app has.
    write("named-filters.json", "[{\"id\":\"f1\",\"name\":\"filter \(variant)\",\"pattern\":\"v\(variant)\"}]")
    write("clash-providers.json", "[]")
    let sniffer = SnifferStore.shared
    sniffer.skipDomain = ["skip\(variant).example.org"]
    sniffer.save()
    OnDemandStore.shared.excludedSSIDs = ["wifi-\(variant)"]
    OnDemandStore.shared.save()
    NtpStore.shared.save()
    try! UsageRecordingSettings(enabled: first).saveCurrent()
    try! InboundAccessSettings.load().save()
    write("mitm-modules/modules.json", "[]")
    defaults.set(first ? "a" : "b", forKey: "ConcordiOS.proxies.style")
    app.proxyStyle.sort = first ? .delay : .name
    app.theme.pureBlack = first
    app.theme.save()
    defaults.set(["\(firstID.uuidString)": ["PROXY": "node-\(variant)"]].jsonData, forKey: "concord.pendingSelections")
    write("selections.json", "{\"\(firstID.uuidString)\":{\"PROXY\":\"node-\(variant)\"}}")
    // Not part of a backup, and never to be touched by one.
    write("ca.key", "device key")
    write("tailscale/state", "device identity")
    app.writeShared()
    try? await Task.sleep(nanoseconds: 900_000_000)
}

extension Dictionary where Key == String, Value == [String: String] {
    var jsonData: Data { try! JSONEncoder().encode(self) }
}

/// The one difference a restore leaves behind on purpose: the id table.
let ignored: Set<String> = ["defaults:ConcordiOS.flclashBackup.idMap.v1"]

func differences(_ a: [String: Data], _ b: [String: Data], byBytes: Bool = false) -> [String] {
    Set(a.keys).union(b.keys).subtracting(byBytes ? [] : ignored).sorted().filter { key in
        guard let x = a[key], let y = b[key] else { return true }
        return byBytes ? x != y : content(x) != content(y)
    }
}

@MainActor
func roundTrip(keep: URL) async throws {
    let app = App()
    await fill(app, 1)
    let zip = try await app.export()
    let before = snapshot()
    await fill(app, 2)
    write("profiles/33333333-3333-4333-8333-333333333333.yaml", "rules: []\n")
    check(!differences(before, snapshot()).isEmpty, "the data was changed")
    check(app.settings.autoUpdateProfiles == false, "changed settings")
    print("summary:", try await app.restore(zip, .override))
    try? await Task.sleep(nanoseconds: 400_000_000)
    let after = snapshot()
    var lost: [String] = []
    for key in differences(before, after) where !key.contains("33333333")
        // Copies named by content for the core, and the time of the save.
        && !(key.hasPrefix("mitm/resources/") && before[key] == nil) && key != "mitm/scripts/scripts.json" {
        lost.append(key)
        print("DIFF \(key)\n   backup:   \(show(before[key]))\n   restored: \(show(after[key]))")
    }
    check(lost.isEmpty, "a restore brings back everything: \(lost)")
    // The other strategy: what the backup has wins, the rest stays.
    await fill(app, 2)
    AddedRulesStore().setRule("DOMAIN,mine.example.org,DIRECT", disabled: false)
    _ = try await app.restore(zip, .compatible)
    let rules = AddedRulesStore().rules
    check(rules.contains("DOMAIN,mine.example.org,DIRECT") && rules.contains("DOMAIN,one.example.org,DIRECT"), "merge keeps both: \(rules)")
    check(CustomProxyStore().proxies.first?.server == "198.51.100.1", "merge takes the backup's node")
    check(app.profiles().first?.name == "Main 1", "merge takes the backup's subscription")
    // What the page says about both: merge deletes nothing, replace deletes what the backup lacks.
    let extra = Profile(id: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!, name: "Mine", kind: .file, urlString: nil,
                        fileName: "mine.yaml", updatedAt: nil, isActive: false, note: nil, autoUpdate: false,
                        autoUpdateIntervalMinutes: nil, subscriptionInfo: nil, exitTargets: [:])
    for strategy in BackupStore.RestoreStrategy.allCases {
        check(strategy.detail == strategy.label + ".detail", "\(strategy.rawValue): name and explanation belong together: \(strategy.label) / \(strategy.detail)")
        await fill(app, 2)
        defaults.set(try! JSONEncoder().encode(app.profiles() + [extra]), forKey: "ConcordiOS.profiles.v1")
        let nodes = CustomProxyStore()
        var node = CustomProxy(); node.name = "mine"; node.type = "ss"; node.server = "192.0.2.77"; node.port = 1
        nodes.proxies.append(node)
        try nodes.save()
        AddedRulesStore().setRule("DOMAIN,mine.example.org,DIRECT", disabled: false)
        _ = try await app.restore(zip, strategy)
        let kept = [app.profiles().contains { $0.name == "Mine" }, CustomProxyStore().proxies.contains { $0.name == "mine" },
                    AddedRulesStore().rules.contains("DOMAIN,mine.example.org,DIRECT")]
        check(kept == Array(repeating: strategy == .compatible, count: 3), "\(strategy.rawValue) keeps own data: \(kept)")
    }
    // Profiles only: settings stay.
    await fill(app, 2)
    _ = try await app.restore(zip, .override, scope: .profilesOnly)
    check(app.profiles().first?.name == "Main 1", "profiles only: the profile is back")
    check(TailnetSettings.load().hostname == "phone-2" && defaults.string(forKey: "ConcordiOS.dashboard.order") == "stats,speed",
          "profiles only: settings untouched")
    try FileManager.default.copyItem(at: zip, to: keep)
    print("PASS: round trip")
}

/// The same backup in a new installation: no id table, no data.
@MainActor
func newPhone(_ zip: URL) async throws {
    let fresh = App()
    _ = try await fresh.restore(zip, .compatible)
    let newID = fresh.profiles().first!.id.uuidString
    check(newID != firstID.uuidString, "a new phone gives profiles its own ids")
    check(FileManager.default.fileExists(atPath: container.appendingPathComponent("profiles/\(newID).yaml").path), "new phone: file of the profile")
    let picks = try JSONDecoder().decode([String: [String: String]].self, from: Data(contentsOf: container.appendingPathComponent("selections.json")))
    let shared = try String(contentsOf: container.appendingPathComponent("config.yaml"), encoding: .utf8)
    check(shared.contains("node-1"), "new phone: the VPN starts with the restored subscription")
    check(picks[newID] == ["PROXY": "node-1"], "new phone: the picks follow the profile: \(picks)")
    check(defaults.string(forKey: "ConcordiOS.dashboard.order") == "speed,traffic,stats", "new phone: home cards")
    check(ExtendConfigStore().settingsByProfile[newID]?.matchTarget == "PROXY", "new phone: profile settings")
    check(OverrideStore.shared.profiles[newID] != nil, "new phone: profile overrides")
    print("PASS: new phone")
}

@MainActor
func foreign(_ zip: URL, on: Bool) async throws {
    let app = App()
    await fill(app, 2)
    print("summary:", try await app.restore(zip, .compatible))
    let profile = app.profiles().first { $0.name == "Old phone" }
    check(profile?.isActive == true && profile?.urlString == "https://old.example.org/sub", "the old subscription is active: \(app.profiles().map(\.name))")
    let yaml = try String(contentsOf: container.appendingPathComponent("profiles/\(profile!.id.uuidString).yaml"), encoding: .utf8)
    check(yaml.contains("old-node"), "its file")
    check(app.profiles().contains { $0.id == firstID }, "the app's own subscription stays")
    check(AddedRulesStore().rules.contains("DOMAIN,old.example.org,DIRECT"), "global rule")
    check(CustomProxyStore().proxies.contains { $0.name == "old-ss" && $0.server == "192.0.2.20" }, "custom node")
    let source = DnsPolicy.source(profileUsable: true, appDns: app.settings.buildDnsDictionary(), preference: app.settings.dnsSourcePreference)
    check((source == DnsPolicy.appSource) == on, "overrideDns \(on): \(source)")
    if on { check(app.settings.dnsNameserver == "192.0.2.111", "overrideDns on: its servers") }
    check(TailnetSettings.load().hostname == "old-phone", "tailscale name")
    check(defaults.string(forKey: "ConcordiOS.dashboard.order") == "stats,speed", "home cards stay: the old app has none")
    print("PASS: old FlClash backup, overrideDns \(on)")
}

@MainActor
func rejects(_ folder: URL) async throws {
    let app = App()
    await fill(app, 2)
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
    check(files.count > 8, "bad files")
    for file in files {
        for strategy in BackupStore.RestoreStrategy.allCases {
            let before = snapshot()
            var message: String?
            do { _ = try await app.restore(file, strategy) } catch { message = error.localizedDescription }
            guard let message else { check(false, "\(file.lastPathComponent) must be refused"); return }
            if strategy == .override { print("  \(file.lastPathComponent): \(message)") }
            check(["备份"].contains { message.contains($0) } && !message.contains("error "), "\(file.lastPathComponent): readable: \(message)")
            try? await Task.sleep(nanoseconds: 50_000_000)
            let changed = differences(before, snapshot(), byBytes: true)
            check(changed.isEmpty, "\(file.lastPathComponent) (\(strategy.rawValue)) changed \(changed)")
        }
    }
    print("PASS: bad files refused, nothing changed")
}

/// A write that fails halfway: a folder sits where a file has to go.
@MainActor
func halfway() async throws {
    let app = App()
    await fill(app, 1)
    let zip = try await app.export()
    await fill(app, 2)
    for blocker in ["mitm-modules/modules.json", "added-rules.json", "extend-config.json", "mitm/scripts/scripts.json",
                    "inbound-access.json", "hosts.json", "mesh.json", "named-filters.json"] {
        let target = container.appendingPathComponent(blocker)
        let kept = try? Data(contentsOf: target)
        try? FileManager.default.removeItem(at: target)
        write(blocker + "/keep", "x")
        for strategy in BackupStore.RestoreStrategy.allCases {
            let before = snapshot()
            let dns = app.settings.dnsNameserver
            var message: String?
            do { _ = try await app.restore(zip, strategy) } catch { message = error.localizedDescription }
            check(message != nil, "\(blocker): a failed write must be reported")
            if strategy == .override { print("  \(blocker): \(message!)") }
            try? await Task.sleep(nanoseconds: 300_000_000)
            // By content: the open stores write their files again when they reload.
            let changed = differences(before, snapshot())
            check(changed.isEmpty, "\(blocker) (\(strategy.rawValue)): mixed state in \(changed)")
            check(app.settings.dnsNameserver == dns, "\(blocker): the open app shows the old settings")
        }
        try FileManager.default.removeItem(at: target)
        if let kept { write(blocker, String(decoding: kept, as: UTF8.self)) }
    }
    print("PASS: a restore that fails halfway changes nothing")
}

// MARK: Outbound mode

/// The app's settings, general.json and the shortcut hold the same mode, picked or not.
@MainActor
func outboundMode() {
    func general() -> [String: Any] {
        (try? Data(contentsOf: ConfigStore.sharedFileURL(name: "general.json")!))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
    func state(_ mode: String) -> ConcordGeneralState {
        try! JSONDecoder().decode(ConcordGeneralState.self, from: Data(#"{"mode":"\#(mode)"}"#.utf8))
    }
    /// The app shows it, the next start uses it, and every config.apply carries `sent`.
    func expect(_ store: SettingsStore, _ mode: String, sent: String?, _ name: String) {
        check(store.mode.rawValue == mode && general()["mode"] as? String == mode, "\(name): shows and starts with \(mode): \(store.mode) \(general()["mode"] ?? "-")")
        check(NetworkRouting.applyMode(plan: nil, general: general()) == sent, "\(name): config.apply carries \(sent ?? "nothing")")
        let restarted = SettingsStore()
        check(restarted.mode.rawValue == mode && restarted.modeChosen == (sent != nil), "\(name): the same after a restart")
    }
    NetworkStore.shared.refresh()

    // Nothing picked: the profile's mode comes through and is only shown.
    var store = SettingsStore()
    store.ensureSharedFilesExist()
    expect(store, "rule", sent: nil, "new install")
    store.save()
    expect(store, "rule", sent: nil, "new install, another setting saved")
    store.adoptExternalState(state("global"))
    expect(store, "global", sent: nil, "the profile's mode")

    // Picked, also when it is the one already shown.
    for mode in [OutboundMode.global, .direct, .rule, .rule] {
        store.chooseMode(mode)
        expect(store, mode.rawValue, sent: mode.rawValue, "picked \(mode.rawValue)")
    }
    store.adoptExternalState(state("direct"))
    expect(store, "direct", sent: "direct", "changed in another control panel")

    // The shortcut: with the app open, closed, and before anything was ever saved.
    AppCore.settingsStore = store
    SettingsStore.persistMode(.global)
    store.save()
    expect(store, "global", sent: "global", "shortcut, app open")
    AppCore.settingsStore = nil
    SettingsStore.persistMode(.rule)
    expect(SettingsStore(), "rule", sent: "rule", "shortcut, app closed")
    testDefaults.removeObject(forKey: "ConcordiOS.settings.v1")
    try? FileManager.default.removeItem(at: ConfigStore.sharedFileURL(name: "general.json")!)
    SettingsStore.persistMode(.direct)
    expect(SettingsStore(), "direct", sent: "direct", "shortcut on a new install")

    // Data of build 9 and 10: no mark in either place.
    for (mode, sent) in [("rule", nil), ("global", "global"), ("direct", "direct")] as [(String, String?)] {
        store.chooseMode(OutboundMode(rawValue: mode)!)
        store.mixedPort = 7893
        store.save()
        var blob = try! JSONSerialization.jsonObject(with: testDefaults.data(forKey: "ConcordiOS.settings.v1")!) as! [String: Any]
        blob["modeChosen"] = nil
        testDefaults.set(try! JSONSerialization.data(withJSONObject: blob), forKey: "ConcordiOS.settings.v1")
        var file = general()
        file["modeChosen"] = nil
        try! JSONSerialization.data(withJSONObject: file).write(to: ConfigStore.sharedFileURL(name: "general.json")!)
        let updated = SettingsStore()
        updated.ensureSharedFilesExist()
        expect(updated, mode, sent: sent, "update, \(mode), extension first")
        updated.save()
        expect(updated, mode, sent: sent, "update, \(mode), saved again")
        check(updated.mixedPort == 7893, "update: other settings stay")
        store = updated
    }
    print("PASS: outbound mode in settings, general.json and the shortcut")
}

@main
struct Tests {
    static func main() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let arguments = CommandLine.arguments
        switch arguments[1] {
        case "roundtrip": try await roundTrip(keep: URL(fileURLWithPath: arguments[2]))
        case "newphone": try await newPhone(URL(fileURLWithPath: arguments[2]))
        case "foreign": try await foreign(URL(fileURLWithPath: arguments[2]), on: arguments[3] == "on")
        case "halfway": try await halfway()
        case "mode": outboundMode()
        case "bad": try await rejects(URL(fileURLWithPath: arguments[2]))
        default: try await safety(Array(arguments.dropFirst()))
        }
    }
}
