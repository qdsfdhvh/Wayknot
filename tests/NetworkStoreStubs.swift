// Small stand-ins for the app types NetworkStore talks to. Shared by
// tools/test_network_store.py and tools/test_network_queue.py.
import Foundation
import Combine

enum ConcordMode { case live, sample }

struct ConcordMeshLogin: Equatable {
    var state: String = ""
    var url: String? = nil
    var error: String? = nil
}

struct ConcordMeshPeer: Equatable {
    var id: String
    var name: String
    var dnsName: String
    var addrs: [String]
    var os: String
    var online: Bool
    var exitOption: Bool
    var lastSeen: Int64
    var keyExpiry: Int64
    var routes: [String]
    var rx: UInt64
    var tx: UInt64
}

struct ConcordMeshStatus: Equatable {
    var network: String
    var state: String
    var login: ConcordMeshLogin
    var error: String? = nil
    var name: String
    var own: ConcordMeshPeer? = nil
    var exitNode: String
    var peers: [ConcordMeshPeer]
}

final class ConcordClient {
    var mode: ConcordMode = .sample
    var meshCalls = 0
    var meshHook: (() async -> Void)?
    var meshResult: Result<ConcordMeshStatus, Error> = .failure(NSError(domain: "stub", code: 1))
    func configApply(profilePath: String?) async throws -> Int { 0 }
    func configPatchMode(_ mode: String) async throws {}
    func meshStatus() async throws -> ConcordMeshStatus {
        meshCalls += 1
        let answer = meshResult
        if let meshHook { await meshHook() }
        return try answer.get()
    }
    func meshLogin() async throws {}
}

enum TunnelError: Error {
    case startCancelled
    case startFailed(String)
    case noManager
    case notRunning
    case noReply
    case timedOut(String, TimeInterval)
    case transitionTimedOut
}

final class TunnelManager {
    static let shared = TunnelManager()
    @Published var status: Int = 0
    var isRunning = false
    var isTransitioning = false
    var isUserInitiatedStop = false
    var userStopGeneration = 0
    func waitForStableConnection() async {}
    func ensureStatusKnown() async -> Bool { true }
    func start() async throws { isRunning = true }
    func start(since generation: Int) async throws { try await start() }
    func mayRestart(since generation: Int) -> Bool { userStopGeneration == generation }
    func stop() async { userStopGeneration += 1; isUserInitiatedStop = true; isRunning = false }
    func stopForReconnect(willRestart: Bool) async { isRunning = false }
}

struct Profile {
    var isActive: Bool
    init(isActive: Bool = true) { self.isActive = isActive }
}

enum WireGuardApplyResult: Equatable {
    case success(warnings: [String])
    case failure(String)
}

final class ProfileStore: ObservableObject {
    @Published var profiles: [Profile] = []
    @Published var activeCustomProfileID: UUID? = nil
    var activeProfile: Profile? { profiles.first(where: { $0.isActive }) }
    var activeProfileYAMLResult: String? = nil
    var activeConfigSourceTextResult: String? = "mode: rule\nproxies:\n  - {name: old, type: direct}\nproxy-groups:\n  - name: PROXY\n    type: select\n    proxies: [old]\nrules: []\n"
    var prepareCalls = 0
    var prepareApplyFlags: [Bool] = []
    var prepareResult: WireGuardApplyResult = .success(warnings: [])
    var prepareHandler: (() async -> WireGuardApplyResult)?
    var savedProfileYAMLs: [String] = []
    func activeProfileYAML() -> String? { activeProfileYAMLResult }
    func activeConfigSourceText() -> String? { activeConfigSourceTextResult }
    func saveActiveProfileYAML(_ text: String) async -> String {
        savedProfileYAMLs.append(text)
        return ""
    }
    func prepareWireGuardNodes(applyConfig: Bool = true) async -> WireGuardApplyResult {
        prepareCalls += 1
        prepareApplyFlags.append(applyConfig)
        if let prepareHandler { return await prepareHandler() }
        return prepareResult
    }
}

final class CustomProfileStore: ObservableObject {
    static let shared = CustomProfileStore()
    @Published var profiles: [Int] = []
}

enum AppCore {
    static weak var profileStore: ProfileStore?
}

enum ConfigStore {
    static var home: URL = FileManager.default.temporaryDirectory
    static let generalSettingsFileName = "general.json"
    static func sharedFileURL(name: String) -> URL? { home.appendingPathComponent(name) }
}

struct WGPear: Codable, Equatable {
    var allowedIps: [String] = []
}

struct CustomProxy: Equatable {
    var id: String = UUID().uuidString
    var name: String = ""
    var type: String = "ss"
    var server: String = ""
    var port: Int = 0
    var wgPrivateKey: String = "test-private"
    var wgPublicKey: String = "test-public"
    var wgAllowedIps: [String] = []
    var wireGuardExtraPeers: [WGPear] = []
    var wgIp: String = ""
    var wgIpv6: String = ""
    var wgClaims: [String]? = nil

    var effectiveWireGuardClaims: [String] {
        if let wgClaims { return wgClaims }
        var ips = wgAllowedIps
        for peer in wireGuardExtraPeers { ips.append(contentsOf: peer.allowedIps) }
        var out: [String] = []
        for raw in ips {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 2, let prefix = Int(parts[1]) {
                if prefix == 0 { continue }
                if !out.contains(value) { out.append(value) }
            } else if parts.count == 1 {
                let normalized = value.contains(":") ? "\(value)/128" : "\(value)/32"
                if !out.contains(normalized) { out.append(normalized) }
            }
        }
        return out
    }
}

final class CustomProxyStore {
    static var proxiesToReturn: [CustomProxy] = []
    static var rawProxiesToReturn: [JSONValue] = []
    var proxies: [CustomProxy] = CustomProxyStore.proxiesToReturn
    var rawProxies: [JSONValue] = CustomProxyStore.rawProxiesToReturn
    init() {}
    static func bakeCurrent(into text: String) -> String { text }
    static func usableWireGuardNodes(in store: CustomProxyStore) -> (names: [String], warnings: [String]) {
        var names: [String] = []
        var warnings: [String] = []
        for proxy in store.proxies where proxy.type == "wireguard" && !proxy.name.isEmpty {
            if proxy.wgPrivateKey.isEmpty {
                warnings.append("WireGuard 节点「\(proxy.name)」无效：私钥，已跳过")
                continue
            }
            if !names.contains(proxy.name) { names.append(proxy.name) }
        }
        for raw in store.rawProxies {
            if let dict = raw.objectValue, dict["type"]?.stringValue == "wireguard",
               let name = dict["name"]?.stringValue, !name.isEmpty, !names.contains(name) {
                names.append(name)
            }
        }
        return (names, warnings)
    }
}

enum MinimalConfig {
    static var yaml: String { "mode: rule\nproxies: []\nrules: []\n" }
}

struct TailnetSettings: Codable, Equatable {
    var enable = false
    var hostname = "concord-ios"
    var controlURL = ""
    var acceptRoutes = false
    var ephemeral = false
    var allowLAN = false
    var dialerProxy = ""
    var exitNode = ""
    var authKey = ""

    enum CodingKeys: String, CodingKey {
        case enable, hostname, ephemeral
        case controlURL = "control-url"
        case acceptRoutes = "accept-routes"
        case allowLAN = "exit-node-allow-lan-access"
        case dialerProxy = "dialer-proxy"
        case exitNode = "exit-node"
        case authKey = "auth-key"
    }

    init() {}

    static func load() -> TailnetSettings {
        guard let file = ConfigStore.sharedFileURL(name: "mesh.json"),
              let data = try? Data(contentsOf: file),
              let settings = try? JSONDecoder().decode([String: Self].self, from: data) else { return Self() }
        return settings["tailscale"] ?? Self()
    }

    func save() throws {
        guard let file = ConfigStore.sharedFileURL(name: "mesh.json") else { return }
        try JSONEncoder().encode(["tailscale": self]).write(to: file, options: .atomic)
    }
}
