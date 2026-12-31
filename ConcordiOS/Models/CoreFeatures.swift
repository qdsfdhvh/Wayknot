import Foundation
import Combine
import Network
#if canImport(UIKit)
import UIKit
#endif

struct InboundAccessSettings: Codable, Equatable {
    var bindAddress = "*"
    var lanAllowedIps = ["0.0.0.0/0", "::/0"]
    var lanDisallowedIps: [String] = []

    static func load() -> Self {
        guard let file = ConfigStore.sharedFileURL(name: "inbound-access.json"),
              let data = try? Data(contentsOf: file),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    static func validCIDR(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]), prefix >= 0 else { return false }
        return (IPv4Address(String(parts[0])) != nil && prefix <= 32) ||
               (IPv6Address(String(parts[0])) != nil && prefix <= 128)
    }

    func save() throws {
        guard bindAddress == "*" || IPv4Address(bindAddress) != nil || IPv6Address(bindAddress) != nil else {
            throw ConcordClientError.transport("监听地址应为 *、IPv4 或 IPv6 地址")
        }
        guard (lanAllowedIps + lanDisallowedIps).allSatisfy(Self.validCIDR) else {
            throw ConcordClientError.transport("访问控制列表包含无效的 IPv4/IPv6 CIDR")
        }
        guard let file = ConfigStore.sharedFileURL(name: "inbound-access.json") else {
            throw ConcordClientError.transport("ts.error.container".l10n(zh: "无法访问共享容器"))
        }
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }

    static func adopt(_ state: ConcordGeneralState) {
        guard let bindAddress = state.bindAddress, let allowed = state.lanAllowedIps,
              let denied = state.lanDisallowedIps else { return }
        let value = Self(bindAddress: bindAddress, lanAllowedIps: allowed, lanDisallowedIps: denied)
        if value != load() { try? value.save() }
    }
}

struct ConcordMeshPeer: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let dnsName: String
    let addrs: [String]
    let os: String
    let online: Bool
    let exitOption: Bool
    let lastSeen: Int64
    let keyExpiry: Int64
    let routes: [String]
    let rx: UInt64
    let tx: UInt64
}

struct ConcordMeshLogin: Codable, Equatable {
    let state: String
    var url: String? = nil
    var error: String? = nil
}

struct ConcordMeshStatus: Codable, Equatable {
    let network: String
    let state: String
    let login: ConcordMeshLogin
    var error: String? = nil
    let name: String
    var own: ConcordMeshPeer? = nil
    let exitNode: String
    let peers: [ConcordMeshPeer]
}

struct ConcordMeshPing: Codable {
    let latencyUs: UInt64
    let path: String
    let via: String
}

extension ConcordClient {
    func featureCall<Result: Decodable>(method: String, params: JSONValue = .object([:]),
                                        resultType: Result.Type) async throws -> Result {
        if mode == .live && !TunnelManager.shared.isRunning {
            if method.hasPrefix("mesh.") {
                throw ConcordClientError.transport("ts.error.needVPN".l10n(zh: "请先连接 VPN，再管理 Tailnet 设备与登录"))
            }
            try await AppCore.shared.ensureStarted()
            return try await AppCore.shared.featureRequest(method: method, params: params, resultType: resultType)
        }
        if mode == .live {
            return try await TunnelController.featureRequest(method: method, paramsData: JSONEncoder().encode(params), resultType: resultType)
        }
        return try await callRaw(method: method, paramsData: JSONEncoder().encode(params), resultType: resultType)
    }

    func meshStatus() async throws -> ConcordMeshStatus {
        try await featureCall(method: "mesh.status", params: .object(["network": .string("tailscale")]), resultType: ConcordMeshStatus.self)
    }

    func meshSnapshot() async throws -> ConcordMeshStatus {
        if mode == .live && !TunnelManager.shared.isRunning { return try await meshStatus() }
        return try await call(method: "mesh.watch", resultType: ConcordMeshStatus.self)
    }

    func meshLogin() async throws {
        let _: EmptyResult = try await featureCall(method: "mesh.login", params: .object(["network": .string("tailscale")]), resultType: EmptyResult.self)
    }

    func meshLogout() async throws {
        let _: EmptyResult = try await featureCall(method: "mesh.logout", params: .object(["network": .string("tailscale")]), resultType: EmptyResult.self)
    }

    func meshSetExitNode(_ node: String) async throws {
        let _: EmptyResult = try await featureCall(method: "mesh.setExitNode", params: .object([
            "network": .string("tailscale"), "exitNode": .string(node)]), resultType: EmptyResult.self)
    }

    func meshPing(_ address: String) async throws -> ConcordMeshPing {
        try await featureCall(method: "mesh.ping", params: .object([
            "network": .string("tailscale"), "addr": .string(address), "timeoutMs": .int(5000)]), resultType: ConcordMeshPing.self)
    }

    func ruleSetInspect(name: String, url: String? = nil) async throws -> ConcordRuleSetInfo {
        var params: [String: JSONValue] = ["name": .string(name)]
        if let url, !url.isEmpty { params["url"] = .string(url) }
        return try await featureCall(method: "ruleSet.inspect", params: .object(params), resultType: ConcordRuleSetInfo.self)
    }

    func applyTailnetSettings() async throws {
        guard mode == .live else { return }
        if TunnelManager.shared.isRunning {
            let generation = TunnelManager.shared.userStopGeneration
            await TunnelManager.shared.stopForReconnect(from: "应用 Tailscale 设置")
            guard !TunnelManager.shared.isRunning else {
                throw ConcordClientError.transport("ts.error.vpnStopping".l10n(zh: "VPN 尚未停止，请稍后重试应用配置"))
            }
            try await TunnelManager.shared.start(since: generation)
        } else {
            return
        }
    }

    func memoryDetails() async throws -> JSONValue {
        try await featureCall(method: "core.stats", params: .object(["view": .string("detail")]), resultType: JSONValue.self)
    }
}

@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()
    @Published private(set) var entries: [ConcordUsageEntry] = []
    @Published private(set) var error: String?
    @Published private(set) var unreadableFiles: [String] = []
    @Published private(set) var revision: UInt64 = 0
    private var reading = false
    private var refreshedAt: Date?
    let cache = UsageJournalCache()

    func refresh(force: Bool = false) async {
        guard !reading, force || (refreshedAt.map { Date().timeIntervalSince($0) >= 15 } ?? true) else { return }
        guard let home = ConfigStore.sharedFileURL(name: "usage")?.deletingLastPathComponent() else { return }
        reading = true
        defer { reading = false }
        let cache = self.cache
        do {
            let report = try await Task.detached(priority: .utility) {
                try UsageJournal.readReport(in: UsageJournal.directory(in: home), cache: cache)
            }.value
            if entries != report.entries { entries = report.entries; revision &+= 1 }
            unreadableFiles = report.issues.map(\.file)
            refreshedAt = Date()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// 按文件缓存的汇总：只有变化的文件需要重新计算贡献。
    nonisolated func summary(for query: UsageHistoryQuery, now: Date = Date(),
                             calendar: Calendar = .current) -> UsageHistorySummary {
        guard let home = ConfigStore.sharedFileURL(name: "usage")?.deletingLastPathComponent() else {
            return UsageHistorySummary()
        }
        return (try? cache.summarize(query, now: now, calendar: calendar,
                                     in: UsageJournal.directory(in: home))) ?? UsageHistorySummary()
    }
}

extension UsageRecordingSettings {
    static func loadCurrent() -> Self {
        guard let file = ConfigStore.sharedFileURL(name: fileName) else { return Self() }
        return load(in: file.deletingLastPathComponent())
    }

    func saveCurrent() throws {
        guard let file = ConfigStore.sharedFileURL(name: Self.fileName) else {
            throw ConcordClientError.transport("ts.error.container".l10n(zh: "无法访问共享容器"))
        }
        try save(in: file.deletingLastPathComponent())
    }
}

struct TailnetSettings: Codable {
    static let legacyDefaultHostname = "concord-ios"

    /// 新默认设备名：按设备类型区分，避免沿用旧 App 的 concord-ios。
    static var defaultHostname: String {
#if canImport(UIKit)
        if UIDevice.current.userInterfaceIdiom == .pad { return "wayknot-ipad" }
#endif
        return "wayknot-iphone"
    }

    /// 只把“正好等于旧默认值”的名字迁移到新默认名；用户自己起过的名字不动。
    static func normalizedHostname(_ value: String) -> String {
        value == legacyDefaultHostname ? defaultHostname : value
    }

    /// 仅允许字母、数字和连字符。
    static func isAllowedHostname(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "-"
        }
    }

    /// For a name from a backup: other apps allow more characters.
    static func cleanedHostname(_ value: String) -> String {
        let cleaned = String(normalizedHostname(value).map { isAllowedHostname(String($0)) ? $0 : "-" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? defaultHostname : cleaned
    }

    var enable = false
    var hostname = TailnetSettings.defaultHostname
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

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enable = try values.decodeIfPresent(Bool.self, forKey: .enable) ?? false
        hostname = Self.normalizedHostname(try values.decodeIfPresent(String.self, forKey: .hostname) ?? Self.defaultHostname)
        controlURL = try values.decodeIfPresent(String.self, forKey: .controlURL) ?? ""
        acceptRoutes = try values.decodeIfPresent(Bool.self, forKey: .acceptRoutes) ?? false
        ephemeral = try values.decodeIfPresent(Bool.self, forKey: .ephemeral) ?? false
        allowLAN = try values.decodeIfPresent(Bool.self, forKey: .allowLAN) ?? false
        dialerProxy = try values.decodeIfPresent(String.self, forKey: .dialerProxy) ?? ""
        exitNode = try values.decodeIfPresent(String.self, forKey: .exitNode) ?? ""
        authKey = try values.decodeIfPresent(String.self, forKey: .authKey) ?? ""
    }

    var backupJSON: [String: Any] {
        ["enable": enable, "hostname": hostname, "controlUrl": controlURL,
         "ephemeral": ephemeral, "acceptRoutes": acceptRoutes, "exitNode": exitNode,
         "exitNodeAllowLanAccess": allowLAN]
    }

    static func restore(_ json: [String: Any]) throws {
        let local = Self.load()
        var value = Self()
        // 备份里没有的字段保留本机值：上游备份故意不带认证密钥和
        // dialerProxy，恢复不能把它们清掉。
        value.authKey = local.authKey
        value.dialerProxy = json["dialerProxy"] as? String ?? local.dialerProxy
        value.enable = json["enable"] as? Bool ?? local.enable
        value.hostname = (json["hostname"] as? String).map(Self.cleanedHostname) ?? local.hostname
        value.controlURL = json["controlUrl"] as? String ?? local.controlURL
        value.ephemeral = json["ephemeral"] as? Bool ?? local.ephemeral
        value.acceptRoutes = json["acceptRoutes"] as? Bool ?? local.acceptRoutes
        value.exitNode = json["exitNode"] as? String ?? local.exitNode
        value.allowLAN = json["exitNodeAllowLanAccess"] as? Bool ?? local.allowLAN
        try value.save()
    }

    static func load() -> TailnetSettings {
        guard let file = ConfigStore.sharedFileURL(name: "mesh.json"),
              let data = try? Data(contentsOf: file),
              let settings = try? JSONDecoder().decode([String: Self].self, from: data) else { return Self() }
        guard let value = settings["tailscale"] else { return Self() }
        // 旧版本磁盘值正好是 concord-ios 时顺手写回迁移后的名字。
        if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawTailscale = raw["tailscale"] as? [String: Any],
           (rawTailscale["hostname"] as? String) == Self.legacyDefaultHostname {
            try? value.save()
        }
        return value
    }

    /// 以磁盘上的最新值为基础，只覆盖用户相对 `original` 改过的字段。
    /// `enable` 始终跟随最新磁盘值（由开关/登录流程维护），避免旧页面把它写回 false。
    func merging(onto latest: TailnetSettings, from original: TailnetSettings) -> TailnetSettings {
        var result = latest
        if hostname != original.hostname { result.hostname = hostname }
        if controlURL != original.controlURL { result.controlURL = controlURL }
        if acceptRoutes != original.acceptRoutes { result.acceptRoutes = acceptRoutes }
        if ephemeral != original.ephemeral { result.ephemeral = ephemeral }
        if allowLAN != original.allowLAN { result.allowLAN = allowLAN }
        if dialerProxy != original.dialerProxy { result.dialerProxy = dialerProxy }
        if exitNode != original.exitNode { result.exitNode = exitNode }
        if authKey != original.authKey { result.authKey = authKey }
        return result
    }

    func save() throws {
        if !controlURL.isEmpty {
            guard let url = URL(string: controlURL),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false, url.user == nil, url.password == nil else {
                throw ConcordClientError.transport("ts.error.controlURL".l10n(zh: "控制服务器必须是有效的 HTTP/HTTPS 地址"))
            }
        }
        guard dialerProxy != "TAILSCALE" else {
            throw ConcordClientError.transport("ts.error.dialer".l10n(zh: "Tailnet 不能以自身作为拨号代理"))
        }
        // Build 1 accepted any name. One that is already in use must not get in
        // the way of other changes, such as turning Tailscale off.
        if !Self.isAllowedHostname(hostname), hostname != Self.load().hostname {
            throw ConcordClientError.transport("ts.error.hostname".l10n(zh: "设备名称只能包含字母、数字和连字符"))
        }
        guard let file = ConfigStore.sharedFileURL(name: "mesh.json") else {
            throw ConcordClientError.transport("ts.error.container".l10n(zh: "无法访问共享容器"))
        }
        try JSONEncoder().encode(["tailscale": self]).write(to: file, options: .atomic)
    }
}
