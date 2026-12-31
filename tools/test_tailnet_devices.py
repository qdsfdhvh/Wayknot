#!/usr/bin/env python3
"""Behavior tests for Tailnet device naming/migration and device list ordering/dedup/marking."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]

def extract_block(text: str, signature: str) -> str:
    start = text.index(signature)
    brace = text.index('{', start)
    depth, end = 1, brace + 1
    while depth:
        depth += (text[end] == '{') - (text[end] == '}')
        end += 1
    return text[start:end]

MODELS = (ROOT / 'ConcordiOS/Models/CoreFeatures.swift').read_text(encoding='utf-8')
SETTINGS = extract_block(MODELS, 'struct TailnetSettings:')

STUBS = r'''import Foundation

enum ConcordClientError: Error { case transport(String) }
enum ConfigStore {
    static var home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    static func sharedFileURL(name: String) -> URL? { home.appendingPathComponent(name) }
}
struct ConcordMeshLogin { var state: String = "idle"; var url: String? = nil; var error: String? = nil }
struct ConcordMeshPeer {
    var id: String = ""
    var name: String = ""
    var dnsName: String = ""
    var addrs: [String] = []
    var os: String = ""
    var online: Bool = false
    var exitOption: Bool = false
    var lastSeen: Int64 = 0
    var keyExpiry: Int64 = 0
    var routes: [String] = []
    var rx: UInt64 = 0
    var tx: UInt64 = 0
}
struct ConcordMeshStatus {
    var network: String = "tailscale"
    var state: String = "needslogin"
    var login: ConcordMeshLogin = ConcordMeshLogin()
    var error: String? = nil
    var name: String = ""
    var own: ConcordMeshPeer? = nil
    var exitNode: String = ""
    var peers: [ConcordMeshPeer] = []
}
''' + SETTINGS + r'''

func input(_ id: String, name: String, online: Bool = true, lastSeen: Int64 = 0,
           addrs: [String] = [], exitOption: Bool = false) -> TailnetDeviceInput {
    TailnetDeviceInput(id: id, name: name, dnsName: "\(name).tail.test", addrs: addrs,
                       os: "iOS", online: online, exitOption: exitOption,
                       lastSeen: lastSeen, keyExpiry: 0, routes: [], rx: 1, tx: 2)
}

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data("FAILED: \(message)\n".utf8))
        exit(1)
    }
}

@main struct TailnetDeviceTests {
    static func main() throws {
        try FileManager.default.createDirectory(at: ConfigStore.home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ConfigStore.home) }

        // --- 设备默认名与迁移 ---
        expect(TailnetSettings.defaultHostname == "wayknot-iphone", "default iphone name on macOS/iOS phone: \(TailnetSettings.defaultHostname)")
        let modelsSource = try String(contentsOf: URL(fileURLWithPath: "ROOT_PLACEHOLDER"), encoding: .utf8)
        expect(modelsSource.contains("wayknot-ipad") && modelsSource.contains("userInterfaceIdiom == .pad"),
               "iPad default name branch exists")
        expect(TailnetSettings().hostname == "wayknot-iphone", "new settings use new default")
        expect(TailnetSettings.normalizedHostname("concord-ios") == TailnetSettings.defaultHostname,
               "old default is migrated")
        expect(TailnetSettings.normalizedHostname("my-custom-phone") == "my-custom-phone",
               "user-chosen name untouched")
        expect(TailnetSettings.normalizedHostname("concord-ios-2") == "concord-ios-2",
               "suffixed name is not auto-renamed")

        // 已保存的旧默认值在 load 时迁移并写回磁盘。
        let file = ConfigStore.sharedFileURL(name: "mesh.json")!
        try Data("{\"tailscale\":{\"enable\":true,\"hostname\":\"concord-ios\"}}".utf8).write(to: file)
        let migrated = TailnetSettings.load()
        expect(migrated.hostname == TailnetSettings.defaultHostname && migrated.enable, "load migrates old default")
        let rawAfter = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let tsAfter = rawAfter["tailscale"] as! [String: Any]
        expect(tsAfter["hostname"] as? String == TailnetSettings.defaultHostname, "migration persisted to disk")

        // 用户自己的名字保持不动。
        try Data("{\"tailscale\":{\"hostname\":\"my-pad-7\"}}".utf8).write(to: file)
        expect(TailnetSettings.load().hostname == "my-pad-7", "custom saved name preserved")

        // 解码缺失字段 / 旧默认值 / 备份恢复。
        let missing = try JSONDecoder().decode(TailnetSettings.self, from: Data("{\"enable\":true}".utf8))
        expect(missing.hostname == TailnetSettings.defaultHostname, "missing hostname decodes to new default")
        let oldDecoded = try JSONDecoder().decode(TailnetSettings.self, from: Data("{\"hostname\":\"concord-ios\"}".utf8))
        expect(oldDecoded.hostname == TailnetSettings.defaultHostname, "decoding old default migrates")
        let customDecoded = try JSONDecoder().decode(TailnetSettings.self, from: Data("{\"hostname\":\"home-iphone\"}".utf8))
        expect(customDecoded.hostname == "home-iphone", "decoding custom name preserved")
        try TailnetSettings.restore(["hostname": "concord-ios", "enable": true])
        expect(TailnetSettings.load().hostname == TailnetSettings.defaultHostname, "restore from old backup migrates")
        try TailnetSettings.restore(["hostname": "backup-name"])
        expect(TailnetSettings.load().hostname == "backup-name", "restore custom backup name preserved")

        // 设备名校验：只允许字母、数字和连字符。
        for valid in ["wayknot-iphone", "my-pad-7", "A-Z9", "a"] {
            expect(TailnetSettings.isAllowedHostname(valid) && TailnetDeviceRules.isAllowedHostname(valid), "valid hostname \(valid)")
        }
        for invalid in ["", "my phone", "my_phone", "中文名", "bad!", "name.tail"] {
            expect(!TailnetSettings.isAllowedHostname(invalid) && !TailnetDeviceRules.isAllowedHostname(invalid), "invalid hostname \(invalid)")
            var settings = TailnetSettings()
            settings.hostname = invalid
            do {
                try settings.save()
                expect(false, "save must reject invalid hostname \(invalid)")
            } catch ConcordClientError.transport {
            } catch {
                expect(false, "unexpected error type for \(invalid): \(error)")
            }
        }
        var good = TailnetSettings()
        good.hostname = "my-pad-2"
        try good.save()
        expect(TailnetSettings.load().hostname == "my-pad-2", "valid hostname saved")

        // --- 设备列表：本机第一行/在线、去重、排序、离线旧名 ---
        let own = input("self", name: "wayknot-iphone", online: false, addrs: ["100.64.0.1"])
        let peers = [
            input("p2", name: "zeta", online: true, lastSeen: 50),
            input("p1", name: "Alpha", online: true, lastSeen: 10),
            input("p1", name: "Alpha duplicate", online: true, lastSeen: 10),
            input("self", name: "wayknot-iphone", online: true, lastSeen: 999),
            input("nas", name: "nas", online: false, lastSeen: 300),
            input("office", name: "office", online: false, lastSeen: 100),
            input("old1", name: "concord-ios", online: false, lastSeen: 200),
            input("old2", name: "concord-ios-2", online: false, lastSeen: 150),
            input("oldonline", name: "concord-ios-1", online: true, lastSeen: 0),
            input("notlegacy1", name: "concord-iosx", online: false, lastSeen: 20),
            input("notlegacy2", name: "my-concord-ios", online: false, lastSeen: 10),
        ]
        let catalog = TailnetDeviceRules.catalog(own: own, peers: peers)
        expect(catalog.own?.id == "self" && catalog.own?.online == true, "own is always online")
        expect(catalog.own?.name == "wayknot-iphone", "own shows name")
        expect(catalog.own?.addrs == ["100.64.0.1"], "own shows address")
        expect(!catalog.onlinePeers.contains { $0.id == "self" } && !catalog.offlinePeers.contains { $0.id == "self" },
               "own peer deduped by id out of other devices")
        expect(catalog.onlinePeers.filter { $0.id == "p1" }.count == 1, "duplicate peer id deduped")
        expect(catalog.onlinePeers.map(\.id) == ["p1", "oldonline", "p2"], "online peers sorted by name, before offline: \(catalog.onlinePeers.map(\.id))")
        expect(catalog.offlinePeers.map(\.id) == ["nas", "old1", "old2", "office", "notlegacy1", "notlegacy2"],
               "offline sorted by lastSeen desc: \(catalog.offlinePeers.map(\.id))")
        expect(catalog.onlineCount == 1 + 3, "online count includes own: \(catalog.onlineCount)")
        expect(catalog.otherDevices.allSatisfy { !$0.isOwn && $0.id != "self" }, "other devices never include own")
        expect(catalog.offlinePeers.first { $0.id == "old1" }?.legacyConcordName == true, "concord-ios flagged legacy")
        expect(catalog.offlinePeers.first { $0.id == "old2" }?.legacyConcordName == true, "concord-ios-2 flagged legacy")
        expect(catalog.offlinePeers.first { $0.id == "notlegacy1" }?.legacyConcordName == false, "concord-iosx not legacy")
        expect(catalog.offlinePeers.first { $0.id == "notlegacy2" }?.legacyConcordName == false, "my-concord-ios not legacy")
        expect(catalog.onlinePeers.first { $0.id == "oldonline" }?.legacyConcordName == false, "online legacy-looking peer not shown as old offline")
        expect(catalog.hasLegacyConcordOffline, "has legacy offline")

        // 没有旧默认名离线设备时不提示。
        let cleanCatalog = TailnetDeviceRules.catalog(own: own, peers: [input("p1", name: "phone", online: false, lastSeen: 10)])
        expect(!cleanCatalog.hasLegacyConcordOffline, "no legacy hint for normal device")

        // excludingOwnPeer: 本机不会再出现在其他设备里，重复 id 去重。
        let ownPeer = ConcordMeshPeer(id: "self", name: "wayknot-iphone", addrs: ["100.64.0.1"], online: true)
        let status = ConcordMeshStatus(
            state: "running",
            own: ownPeer,
            peers: [
                ConcordMeshPeer(id: "self", name: "wayknot-iphone", addrs: ["100.64.0.1"], online: true),
                ConcordMeshPeer(id: "p1", name: "phone", online: true),
                ConcordMeshPeer(id: "p1", name: "phone dup", online: true),
                ConcordMeshPeer(id: "p2", name: "nas", online: false),
            ])
        let filtered = status.excludingOwnPeer()
        expect(filtered.peers.map(\.id) == ["p1", "p2"], "excludingOwnPeer filters own + duplicate ids: \(filtered.peers.map(\.id))")
        expect(status.otherPeers.count == 2, "otherPeers excludes own")
        expect(filtered.own?.id == "self", "own kept")

        // 未登录 / 登录过期 / 等待批准 / 失败：旧会话的设备列表、在线数、出口节点必须隐藏。
        for state in ["needslogin", "needsapproval", "needsmachineauth", "failed", "stopped", "starting"] {
            let stale = ConcordMeshStatus(
                state: state, own: ownPeer, exitNode: "p1",
                peers: [
                    ConcordMeshPeer(id: "p1", name: "phone", online: true, exitOption: true),
                    ConcordMeshPeer(id: "p2", name: "nas", online: true),
                ])
            expect(!stale.isLoggedInSession, "\(state): not logged in")
            expect(stale.deviceListStatus == nil, "\(state): device list hidden")
            let cleared = stale.clearingStaleSessionData()
            expect(cleared.own == nil && cleared.peers.isEmpty && cleared.exitNode.isEmpty,
                   "\(state): stale own/peers/exit node cleared")
            expect(cleared.state == state && cleared.login.state == stale.login.state,
                   "\(state): status identity preserved")
        }
        let fresh = ConcordMeshStatus(
            state: "running", own: ownPeer, exitNode: "p2",
            peers: [
                ConcordMeshPeer(id: "self", name: "wayknot-iphone", online: true),
                ConcordMeshPeer(id: "p1", name: "phone", online: true, exitOption: true),
                ConcordMeshPeer(id: "p2", name: "nas", online: false),
            ])
        expect(fresh.isLoggedInSession, "running: logged in")
        expect(fresh.deviceListStatus?.peers.map(\.id) == ["p1", "p2"], "running: own excluded from device list")
        expect(fresh.deviceListStatus?.own?.id == "self", "running: own shown")
        expect(fresh.clearingStaleSessionData().own?.id == "self", "running: own kept after sanitize")
        expect(fresh.deviceListStatus?.otherPeers.count == 2, "running: other count")

        print("PASS: device name default/migration/validation, own-first device catalog, online/offline ordering, legacy concord detection, own dedup, stale session visibility")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='concord-tailnet-devices-') as temporary:
    directory = Path(temporary)
    source = STUBS.replace('ROOT_PLACEHOLDER', str(ROOT / 'ConcordiOS/Models/CoreFeatures.swift'))
    test_file = directory / 'TailnetDeviceTests.swift'
    test_file.write_text(source, encoding='utf-8')
    devices_src = ROOT / 'ConcordiOS/Models/TailnetDevices.swift'

    def compile_run(label: str, devices_text: str | None = None):
        target = devices_src
        if devices_text is not None:
            target = directory / f'MutatedDevices-{label}.swift'
            target.write_text(devices_text, encoding='utf-8')
        binary = directory / f'devices-{label}'
        subprocess.run([
            'swiftc', '-swift-version', '5', '-parse-as-library',
            str(ROOT / 'ConcordiOS/Models/Localization.swift'),
            str(test_file), str(target), '-o', str(binary),
        ], check=True)
        return subprocess.run([str(binary)], capture_output=True, text=True)

    result = compile_run('base')
    if result.returncode != 0:
        print(result.stdout)
        print(result.stderr)
        raise SystemExit(result.returncode)
    print(result.stdout.strip())

    devices_source = devices_src.read_text(encoding='utf-8')
    models_source = (ROOT / 'ConcordiOS/Models/CoreFeatures.swift').read_text(encoding='utf-8')
    # Reverse checks on the migration & catalog rules.
    model_mutations = [
        ('user custom hostname overwritten',
         'value == legacyDefaultHostname ? defaultHostname : value',
         'defaultHostname'),
    ]
    for index, (label, old, new) in enumerate(model_mutations):
        assert old in models_source, label
        mutated_models = models_source.replace(old, new, 1)
        mutated_settings = extract_block(mutated_models, 'struct TailnetSettings:')
        mutated_source = STUBS.replace(extract_block(STUBS, 'struct TailnetSettings:'), mutated_settings, 1)
        mutated_source = mutated_source.replace('ROOT_PLACEHOLDER', str(ROOT / 'ConcordiOS/Models/CoreFeatures.swift'))
        mutated_test = directory / f'MutatedTests-{index}.swift'
        mutated_test.write_text(mutated_source, encoding='utf-8')
        # compile mutated test source (without the 2nd TailnetDevices arg) + original devices
        binary = directory / f'mutated-models-{index}'
        subprocess.run([
            'swiftc', '-swift-version', '5', '-parse-as-library',
            str(ROOT / 'ConcordiOS/Models/Localization.swift'),
            str(mutated_test), str(devices_src), '-o', str(binary),
        ], check=True)
        mutated_result = subprocess.run([str(binary)], capture_output=True, text=True)
        assert mutated_result.returncode != 0, f'reverse check failed: {label}'
        print(f'REVERSE OK ({label}): mutated code failed behavior tests with exit {mutated_result.returncode}')

    device_mutations = [
        ('stale devices exposed when not logged in',
         'isLoggedInSession ? excludingOwnPeer() : nil',
         'excludingOwnPeer()'),
        ('needs approval treated as logged in',
         'if value == "needsapproval" || value == "needsmachineauth" { return false }\n        return value == "running"',
         'return value == "running" || value == "needsapproval"'),
        ('stale own not cleared',
         'name: name, own: nil, exitNode: "", peers: [])',
         'name: name, own: own, exitNode: exitNode, peers: [])'),
        ('own not deduped from peers',
         'if !ownID.isEmpty && peer.id == ownID { continue }',
         'if false { continue }'),
        ('online/offline ordering flipped',
         'let online = uniquePeers.filter(\\.online).sorted {',
         'let online = uniquePeers.filter { !$0.online }.sorted {'),
        ('legacy name prefix too broad',
         'guard suffix.first == "-" else { return false }',
         'return true'),
    ]
    for index, (label, old, new) in enumerate(device_mutations):
        assert old in devices_source, label
        mutated = directory / f'MutatedDevices{index}.swift'
        mutated.write_text(devices_source.replace(old, new, 1), encoding='utf-8')
        reverse = compile_run(f'mut{index}', mutated.read_text(encoding='utf-8'))
        assert reverse.returncode != 0, f'reverse check failed: {label}'
        print(f'REVERSE OK ({label}): mutated code failed behavior tests with exit {reverse.returncode}')

    # Wiring checks: Tailscale page, home card, exit nodes and NetworkStore all
    # gate stale session devices; logout clears them immediately.
    page_src = (ROOT / 'ConcordiOS/Views/Networks/TailscalePage.swift').read_text(encoding='utf-8')
    home_src = (ROOT / 'ConcordiOS/Views/Networks/HomeNetworksView.swift').read_text(encoding='utf-8')
    store_src = (ROOT / 'ConcordiOS/Models/NetworkStore.swift').read_text(encoding='utf-8')
    assert 'case .preparing, .requestingLink, .waitingAuthorization, .windowClosed,\n             .needsApproval, .failed:\n            return false' in page_src
    assert 'effectiveStatus?.deviceListStatus' in page_src
    assert 'guard isLoggedIn else { return [] }' in page_src
    assert 'store.clearMeshData()' in page_src.split('networks.tailscale.logout', 1)[1]
    assert 'clearingStaleSessionData()' in store_src
    assert 'func clearMeshData()' in store_src
    assert 'phaseShowsDevices' in home_src and 'status.isLoggedInSession' in home_src
    print('PASS: Tailscale page/home/exit nodes hide stale devices and logout/account switch clears them')
