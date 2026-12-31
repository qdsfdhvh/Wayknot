import Foundation

/// Tailnet 设备列表的纯展示模型（不依赖 SwiftUI / UIKit，便于行为测试）。
struct TailnetDeviceInput: Equatable {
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

struct TailnetDevice: Identifiable, Equatable {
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
    let isOwn: Bool
    let legacyConcordName: Bool
}

struct TailnetDeviceCatalog: Equatable {
    let own: TailnetDevice?
    let onlinePeers: [TailnetDevice]
    let offlinePeers: [TailnetDevice]

    /// 在线数量包含本机（连接正常时本机一定在线）。
    var onlineCount: Int { (own == nil ? 0 : 1) + onlinePeers.count }
    var hasOffline: Bool { !offlinePeers.isEmpty }
    var hasLegacyConcordOffline: Bool { offlinePeers.contains(where: \.legacyConcordName) }
    /// 首页卡片等“其他设备”口径：永远不含本机。
    var otherDevices: [TailnetDevice] { onlinePeers + offlinePeers }
}

enum TailnetDeviceRules {
    static let legacyHostname = "concord-ios"
    static let adminMachinesURL = URL(string: "https://login.tailscale.com/admin/machines")!

    /// 旧默认名 concord-ios 以及核心自动加后缀的 concord-ios-1、concord-ios-2…
    static func isLegacyConcordName(_ raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard name.hasPrefix(legacyHostname) else { return false }
        let suffix = name.dropFirst(legacyHostname.count)
        if suffix.isEmpty { return true }
        guard suffix.first == "-" else { return false }
        let digits = suffix.dropFirst()
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }

    /// 设备名只允许字母、数字和连字符，且至少一个字符。
    static func isAllowedHostname(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        return raw.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "-"
        }
    }

    static func device(from input: TailnetDeviceInput, isOwn: Bool) -> TailnetDevice {
        let trimmedName = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackDNS = input.dnsName.split(separator: ".").first.map(String.init) ?? ""
        let displayName = trimmedName.isEmpty ? fallbackDNS : trimmedName
        return TailnetDevice(
            id: input.id,
            name: displayName,
            dnsName: input.dnsName,
            addrs: input.addrs,
            os: input.os,
            online: isOwn ? true : input.online,
            exitOption: input.exitOption,
            lastSeen: input.lastSeen,
            keyExpiry: input.keyExpiry,
            routes: input.routes,
            rx: input.rx,
            tx: input.tx,
            isOwn: isOwn,
            legacyConcordName: (isOwn || input.online) ? false : isLegacyConcordName(displayName))
    }

    /// 本机在最前；其他设备按 id 去重（不会重复出现本机）；在线的在前，
    /// 离线的按最近在线时间倒序。在线数量包含本机。
    static func catalog(own: TailnetDeviceInput?, peers: [TailnetDeviceInput]) -> TailnetDeviceCatalog {
        let ownDevice = own.map { device(from: $0, isOwn: true) }
        var seen = Set<String>()
        if let ownDevice, !ownDevice.id.isEmpty { seen.insert(ownDevice.id) }
        var uniquePeers: [TailnetDevice] = []
        for peer in peers {
            if !peer.id.isEmpty && !seen.insert(peer.id).inserted { continue }
            guard !(ownDevice != nil && peer.id == ownDevice?.id) else { continue }
            uniquePeers.append(device(from: peer, isOwn: false))
        }
        let online = uniquePeers.filter(\.online).sorted {
            let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
            return cmp == .orderedSame ? $0.id < $1.id : cmp == .orderedAscending
        }
        let offline = uniquePeers.filter { !$0.online }.sorted {
            if $0.lastSeen != $1.lastSeen { return $0.lastSeen > $1.lastSeen }
            let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
            return cmp == .orderedSame ? $0.id < $1.id : cmp == .orderedAscending
        }
        return TailnetDeviceCatalog(own: ownDevice, onlinePeers: online, offlinePeers: offline)
    }
}

extension ConcordMeshStatus {
    /// Only a running node with a logged-in session may expose its own
    /// device, peer list or selected exit node. Needs-login / needs-approval
    /// / failed / stopped statuses can still carry the previous account's
    /// peers after expiry or logout; hide those stale devices everywhere.
    var isLoggedInSession: Bool {
        let value = state.lowercased()
        if value == "needsapproval" || value == "needsmachineauth" { return false }
        return value == "running"
    }

    /// The status with stale session data removed: own/peers/exit node only
    /// survive while the session is actually logged in.
    func clearingStaleSessionData() -> ConcordMeshStatus {
        guard isLoggedInSession else {
            return ConcordMeshStatus(
                network: network, state: state, login: login, error: error,
                name: name, own: nil, exitNode: "", peers: [])
        }
        return excludingOwnPeer()
    }

    /// Status suitable for device list / online count / exit node rows.
    var deviceListStatus: ConcordMeshStatus? {
        isLoggedInSession ? excludingOwnPeer() : nil
    }
    /// 核心 digest 的 self 与 peers 理论上互斥，但界面/出口节点/首页计数都按 id
    /// 再过滤一次，确保本机永远不会被当成“其他设备”。
    func excludingOwnPeer() -> ConcordMeshStatus {
        let ownID = own?.id ?? ""
        var seen = Set<String>()
        var filtered: [ConcordMeshPeer] = []
        for peer in peers {
            if !ownID.isEmpty && peer.id == ownID { continue }
            if !peer.id.isEmpty && !seen.insert(peer.id).inserted { continue }
            filtered.append(peer)
        }
        return ConcordMeshStatus(
            network: network, state: state, login: login, error: error,
            name: name, own: own, exitNode: exitNode, peers: filtered)
    }

    var otherPeers: [ConcordMeshPeer] { excludingOwnPeer().peers }
}
