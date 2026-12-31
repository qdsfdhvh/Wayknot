import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Custom proxies + filter overrides (FlClash: Tools ->
// 进阶配置 -> 代理 / 过滤器)
// FlClash keeps custom proxies and per-group filters in its own
// database and merges them into the config it builds. Concord's
// config.apply overlay does NOT carry proxies (the profile owns
// them — see PacketTunnelProvider's header comment), so on iOS the
// equivalent is: store the proxies here (App Group
// custom-proxies.json), and bake them into the active profile's
// YAML under `proxies:` — between `# concord-ios 自定义代理 开始`
// and `# concord-ios 自定义代理 结束` markers, so they can be
// removed and re-inserted cleanly. ProfileStore re-applies them
// after every subscription update of the active profile, so a
// subscription refresh never loses them. The same marker trick
// applies per-group `filter:` overrides (filter-overrides.json).

/// An additional WireGuard peer kept verbatim from an imported `.conf`
/// (the form edits the first peer through the `wg*` fields below).
struct WGPear: Codable, Equatable {
    var server: String = ""
    var port: Int = 0
    var publicKey: String = ""
    var preSharedKey: String = ""
    var allowedIps: [String] = []
}

/// User-facing validation/save failure for a WireGuard draft.
struct WireGuardSaveError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct CustomProxy: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var type: String
    var server: String
    var port: Int
    var password: String
    /// Username (v0.2.188, G25): socks5 / http read `username`
    /// (core parse.rs); openvpn keeps its own `ovpnUsername`
    /// (a different field — do not confuse the two).
    var username: String = ""
    /// Hysteria2 port list / range (v0.2.188, G24): a string
    /// like "20000-30000" or "8080,8081" (core `ports: String`).
    /// When set, `port` may be 0 — the core errors only when
    /// BOTH port and ports are empty.
    var ports: String = ""
    var uuid: String
    var cipher: String
    var tls: Bool
    var sni: String
    var network: String
    var udp: Bool
    // OpenVPN (v0.2.151, core crates/config/src/proxy/openvpn.rs):
    // `cipher` above is reused for the OpenVPN cipher (empty =
    // core default AES-128-GCM) and `password` for auth-user-pass.
    // All fields below carry declaration defaults, so the
    // synthesized Codable decoder tolerates files saved before
    // they existed. `peer-info` / `ip-stack` are NOT exposed in
    // the form (reachable via raw definitions, kept verbatim).
    var ovpnProto: String = "udp"
    var ovpnCa: String = ""
    var ovpnCert: String = ""
    var ovpnKey: String = ""
    var ovpnTlsAuth: String = ""
    var ovpnTlsCrypt: String = ""
    var ovpnTlsCryptV2: String = ""
    var ovpnKeyDirection: String = ""
    var ovpnUsername: String = ""
    var ovpnDataCiphers: String = ""
    var ovpnDataCiphersFallback: String = ""
    var ovpnAuth: String = ""
    var ovpnCompLzo: Bool = false
    var ovpnPing: Int = 0
    var ovpnPingRestart: Int = 0
    var ovpnTranWindow: Int = 0
    var ovpnHandshakeTimeout: Int = 0
    var ovpnMtu: Int = 0
    var ovpnRemoteDnsResolve: Bool = false
    var ovpnDns: String = ""

    // MARK: - v0.2.189 (G27/G28): node-form expansion to the
    // core's parseable types (pin 0a3bd24,
    // crates/config/src/proxy/parse.rs + parse/tls.rs + parse/ss.rs).
    // Every field carries a declaration default so the synthesized
    // Codable decoder tolerates files saved before it existed.
    // `ports` (above) is reused by mieru as `port-range:` — the
    // same "port list/range string", a different YAML key per type.

    /// Node-level dialer (G26, CommonOpts.dialer_proxy): a
    /// proxy/group name (or DIRECT) this node dials through.
    var dialerProxy: String = ""
    /// CommonOpts: TCP fast open / MPTCP.
    var tfo: Bool = false
    var mptcp: Bool = false
    /// CommonOpts: outgoing interface name.
    var interfaceName: String = ""
    /// CommonOpts: routing mark (nil = unset).
    var routingMark: Int? = nil
    /// CommonOpts: ip-version ("ipv4"/"ipv6"/"ipv4-prefer"/
    /// "ipv6-prefer", empty = core default).
    var ipVersion: String = ""
    /// vmess only: alterId (core reads the key `alterid`,
    /// case-insensitively — lenient.rs lowercases keys — so the
    /// mihomo spelling `alterId` parses; default 0).
    var alterId: Int? = nil
    /// vless only: flow / encryption (default "none").
    var flow: String = ""
    var encryption: String = ""
    /// tuic only: token (authenticates with a token OR with
    /// uuid + password — core parse_tuic quarantines a node
    /// that has neither).
    var token: String = ""
    /// hysteria2 only: obfs type ("salamander") + password, up/down
    /// as human bandwidth strings ("10 Mbps"), hop interval as a
    /// STRING ("30s") — do NOT share with hysteria v1's Int
    /// hop interval (different types in the core).
    var hyObfs: String = ""
    var hyObfsPassword: String = ""
    var hyUp: String = ""
    var hyDown: String = ""
    var hyHopInterval: String = ""
    /// hysteria v1 only: up/down are REQUIRED strings
    /// (parse_hysteria req_string), auth/auth-str/obfs/
    /// obfs-protocol/protocol strings, hop interval in SECONDS.
    var hysteriaUp: String = ""
    var hysteriaDown: String = ""
    var hysteriaAuth: String = ""
    var hysteriaAuthStr: String = ""
    var hysteriaObfs: String = ""
    var hysteriaObfsProtocol: String = ""
    var hysteriaProtocol: String = ""
    var hysteriaHopInterval: Int? = nil
    /// ss only: plugin name + plugin-opts {mode, host, path, tls}.
    /// obfs mode must be "tls"/"http" (core parse/ss.rs errors
    /// otherwise); host defaults to bing.com in the core.
    var plugin: String = ""
    var pluginMode: String = ""
    var pluginHost: String = ""
    var pluginPath: String = ""
    var pluginTls: Bool = false
    /// ss only: udp-over-tcp + client fingerprint.
    var udpOverTcp: Bool = false
    var ssClientFingerprint: String = ""
    /// socks5/http only: TLS toggle. NOTE (core parse.rs):
    /// http reads `sni` via plain_tls, but socks5 FORCES
    /// server_name empty — so socks5 has NO sni field; the
    /// shared `sni` property below is reused for http only.
    var tlsEnabled: Bool = false
    /// TLS types + socks5/http: skip-cert-verify.
    var skipCertVerify: Bool = false
    /// http only: headers as "Key: value" lines.
    var httpHeaders: String = ""
    /// TLS types: alpn list, utls fingerprint, client
    /// fingerprint, certificate / private key (PEM), name-cert-
    /// verify (a STRING in the core: "true"/"false" or a name),
    /// reality-opts {public-key, short-id,
    /// support-x25519mlkem768}. `alpn` is also reused by
    /// shadowquic; `clientFingerprint` is the TlsOpts field
    /// (ss uses `ssClientFingerprint` above — a different key).
    var alpn: [String] = []
    var fingerprint: String = ""
    var clientFingerprint: String = ""
    var certificate: String = ""
    var privateKey: String = ""
    var nameCertVerify: String = ""
    var realityPublicKey: String = ""
    var realityShortId: String = ""
    var realityMlkem: Bool = false
    /// Transport sub-options (vmess/vless/trojan, per network):
    /// ws-opts {path, headers:{Host}, max-early-data,
    /// early-data-header-name}, grpc-opts {grpc-service-name},
    /// h2-opts {host[], path}, http-opts {method, path[]},
    /// xhttp-opts {path, host}. NOTE: top-level `ws-path` /
    /// `ws-headers` are IGNORED by the core (parse.rs: "it was
    /// removed; write ws-opts.path") — always emit the nested
    /// blocks. List fields are comma-separated in the form.
    var wsPath: String = ""
    var wsHost: String = ""
    var wsMaxEarlyData: Int? = nil
    var wsEarlyDataHeaderName: String = ""
    var httpMethod: String = ""
    var httpPath: [String] = []
    var h2Host: [String] = []
    var h2Path: String = ""
    var grpcServiceName: String = ""
    var xhttpPath: String = ""
    var xhttpHost: String = ""
    /// ssr only: protocol/obfs are REQUIRED (req_string).
    var ssrProtocol: String = ""
    var ssrObfs: String = ""
    var ssrProtocolParam: String = ""
    var ssrObfsParam: String = ""
    /// snell only: psk REQUIRED; version (nil = core default);
    /// obfs-opts {mode, host} (mode "shadow-tls"/"jls" take
    /// nested opts the form does not edit — raw track only).
    var snellPsk: String = ""
    var snellVersion: Int? = nil
    var snellReuse: Bool = false
    var snellObfsMode: String = ""
    var snellObfsHost: String = ""
    /// mieru only: transport/username/password REQUIRED;
    /// `ports` above is reused as `port-range:`.
    var mieruTransport: String = ""
    var mieruMultiplexing: String = ""
    var mieruHandshakeMode: String = ""
    var mieruTrafficPattern: String = ""
    /// ssh only: username REQUIRED; host-key(-algorithms) lists.
    var sshPrivateKey: String = ""
    var sshPrivateKeyPassphrase: String = ""
    var sshHostKey: [String] = []
    var sshHostKeyAlgorithms: [String] = []
    /// wireguard only: private-key REQUIRED; server/port/
    /// public-key/pre-shared-key/allowed-ips form the single-peer
    /// case (peers/amnezia/ip-stack are raw track only).
    var wgPrivateKey: String = ""
    var wgPublicKey: String = ""
    var wgPreSharedKey: String = ""
    var wgIp: String = ""
    var wgIpv6: String = ""
    var wgAllowedIps: [String] = []
    var wgMtu: Int? = nil
    var wgDns: [String] = []
    var wgPersistentKeepalive: Int? = nil
    var wgRefreshServerIpInterval: Int? = nil
    var wgRemoteDnsResolve: Bool = false
    /// wireguard: peers after the first (imported `.conf` files may
    /// carry several `[Peer]` sections). The first peer stays in the
    /// `server` / `port` / `wgPublicKey` / ... fields above.
    var wgExtraPeers: [WGPear]? = nil
    /// wireguard: the internal subnets this node takes over (the
    /// app-side routing claims, never written to the core YAML).
    /// Optional so older custom-proxies.json / backup data without
    /// the key still decodes; nil means derive from `allowed-ips`
    /// (non-zero prefixes only).
    var wgClaims: [String]? = nil
    /// wireguard: the user said this node needs no home subnet, so the app
    /// stops asking. App-side only, never written to the core YAML.
    var wgHomeSubnetDismissed: Bool? = nil
    /// Non-nil view of `wgExtraPeers` (optional so older
    /// custom-proxies.json files without the key still decode).
    var wireGuardExtraPeers: [WGPear] { wgExtraPeers ?? [] }
    /// Claims used for routing: an explicit `wgClaims` (even an
    /// empty one) wins; otherwise the non-default AllowedIPs of the
    /// node and its extra peers. Default routes (prefix 0) mean
    /// "can take the rest" and are never claims.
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
    /// shadowquic/tuic: congestion-controller (shared key).
    /// shadowquic reuses `sni` + `alpn` above; its own fields:
    var congestionController: String = ""
    var sqQuicVersions: [String] = []
    var sqUp: String = ""
    var sqDown: String = ""
    var sqUdpOverStream: Bool = false
    /// tuic only: ip (bind IP for the QUIC socket).
    var tuicIp: String = ""
    /// anytls only: client-metadata string + disable-reuse.
    /// (password + sni are reused from above.)
    var anytlsClientMetadata: String = ""
    var anytlsDisableReuse: Bool = false

    init(id: String = UUID().uuidString, name: String = "", type: String = "ss",
         server: String = "", port: Int = 0, password: String = "",
         username: String = "", ports: String = "",
         uuid: String = "", cipher: String = "", tls: Bool = false,
         sni: String = "", network: String = "", udp: Bool = false,
         ovpnProto: String = "udp", ovpnCa: String = "", ovpnCert: String = "",
         ovpnKey: String = "", ovpnTlsAuth: String = "", ovpnTlsCrypt: String = "",
         ovpnTlsCryptV2: String = "", ovpnKeyDirection: String = "",
         ovpnUsername: String = "", ovpnDataCiphers: String = "",
         ovpnDataCiphersFallback: String = "", ovpnAuth: String = "",
         ovpnCompLzo: Bool = false, ovpnPing: Int = 0, ovpnPingRestart: Int = 0,
         ovpnTranWindow: Int = 0, ovpnHandshakeTimeout: Int = 0, ovpnMtu: Int = 0,
         ovpnRemoteDnsResolve: Bool = false, ovpnDns: String = "",
         dialerProxy: String = "", tfo: Bool = false, mptcp: Bool = false,
         interfaceName: String = "", routingMark: Int? = nil, ipVersion: String = "",
         alterId: Int? = nil, flow: String = "", encryption: String = "",
         token: String = "", hyObfs: String = "", hyObfsPassword: String = "",
         hyUp: String = "", hyDown: String = "", hyHopInterval: String = "",
         hysteriaUp: String = "", hysteriaDown: String = "", hysteriaAuth: String = "",
         hysteriaAuthStr: String = "", hysteriaObfs: String = "",
         hysteriaObfsProtocol: String = "", hysteriaProtocol: String = "",
         hysteriaHopInterval: Int? = nil, plugin: String = "", pluginMode: String = "",
         pluginHost: String = "", pluginPath: String = "", pluginTls: Bool = false,
         udpOverTcp: Bool = false, ssClientFingerprint: String = "",
         tlsEnabled: Bool = false, skipCertVerify: Bool = false,
         httpHeaders: String = "", alpn: [String] = [], fingerprint: String = "",
         clientFingerprint: String = "", certificate: String = "",
         privateKey: String = "", nameCertVerify: String = "",
         realityPublicKey: String = "", realityShortId: String = "",
         realityMlkem: Bool = false, wsPath: String = "", wsHost: String = "",
         wsMaxEarlyData: Int? = nil, wsEarlyDataHeaderName: String = "",
         httpMethod: String = "", httpPath: [String] = [], h2Host: [String] = [],
         h2Path: String = "", grpcServiceName: String = "", xhttpPath: String = "",
         xhttpHost: String = "", ssrProtocol: String = "", ssrObfs: String = "",
         ssrProtocolParam: String = "", ssrObfsParam: String = "",
         snellPsk: String = "", snellVersion: Int? = nil, snellReuse: Bool = false,
         snellObfsMode: String = "", snellObfsHost: String = "",
         mieruTransport: String = "", mieruMultiplexing: String = "",
         mieruHandshakeMode: String = "", mieruTrafficPattern: String = "",
         sshPrivateKey: String = "", sshPrivateKeyPassphrase: String = "",
         sshHostKey: [String] = [], sshHostKeyAlgorithms: [String] = [],
         wgPrivateKey: String = "", wgPublicKey: String = "",
         wgPreSharedKey: String = "", wgIp: String = "", wgIpv6: String = "",
         wgAllowedIps: [String] = [], wgMtu: Int? = nil, wgDns: [String] = [],
         wgPersistentKeepalive: Int? = nil, wgRefreshServerIpInterval: Int? = nil,
         wgRemoteDnsResolve: Bool = false, wgClaims: [String]? = nil,
         wgHomeSubnetDismissed: Bool? = nil,
         congestionController: String = "",
         sqQuicVersions: [String] = [], sqUp: String = "", sqDown: String = "",
         sqUdpOverStream: Bool = false, tuicIp: String = "",
         anytlsClientMetadata: String = "", anytlsDisableReuse: Bool = false) {
        self.id = id
        self.name = name
        self.type = type
        self.server = server
        self.port = port
        self.password = password
        self.username = username
        self.ports = ports
        self.uuid = uuid
        self.cipher = cipher
        self.tls = tls
        self.sni = sni
        self.network = network
        self.udp = udp
        self.ovpnProto = ovpnProto
        self.ovpnCa = ovpnCa
        self.ovpnCert = ovpnCert
        self.ovpnKey = ovpnKey
        self.ovpnTlsAuth = ovpnTlsAuth
        self.ovpnTlsCrypt = ovpnTlsCrypt
        self.ovpnTlsCryptV2 = ovpnTlsCryptV2
        self.ovpnKeyDirection = ovpnKeyDirection
        self.ovpnUsername = ovpnUsername
        self.ovpnDataCiphers = ovpnDataCiphers
        self.ovpnDataCiphersFallback = ovpnDataCiphersFallback
        self.ovpnAuth = ovpnAuth
        self.ovpnCompLzo = ovpnCompLzo
        self.ovpnPing = ovpnPing
        self.ovpnPingRestart = ovpnPingRestart
        self.ovpnTranWindow = ovpnTranWindow
        self.ovpnHandshakeTimeout = ovpnHandshakeTimeout
        self.ovpnMtu = ovpnMtu
        self.ovpnRemoteDnsResolve = ovpnRemoteDnsResolve
        self.ovpnDns = ovpnDns
        self.dialerProxy = dialerProxy
        self.tfo = tfo
        self.mptcp = mptcp
        self.interfaceName = interfaceName
        self.routingMark = routingMark
        self.ipVersion = ipVersion
        self.alterId = alterId
        self.flow = flow
        self.encryption = encryption
        self.token = token
        self.hyObfs = hyObfs
        self.hyObfsPassword = hyObfsPassword
        self.hyUp = hyUp
        self.hyDown = hyDown
        self.hyHopInterval = hyHopInterval
        self.hysteriaUp = hysteriaUp
        self.hysteriaDown = hysteriaDown
        self.hysteriaAuth = hysteriaAuth
        self.hysteriaAuthStr = hysteriaAuthStr
        self.hysteriaObfs = hysteriaObfs
        self.hysteriaObfsProtocol = hysteriaObfsProtocol
        self.hysteriaProtocol = hysteriaProtocol
        self.hysteriaHopInterval = hysteriaHopInterval
        self.plugin = plugin
        self.pluginMode = pluginMode
        self.pluginHost = pluginHost
        self.pluginPath = pluginPath
        self.pluginTls = pluginTls
        self.udpOverTcp = udpOverTcp
        self.ssClientFingerprint = ssClientFingerprint
        self.tlsEnabled = tlsEnabled
        self.skipCertVerify = skipCertVerify
        self.httpHeaders = httpHeaders
        self.alpn = alpn
        self.fingerprint = fingerprint
        self.clientFingerprint = clientFingerprint
        self.certificate = certificate
        self.privateKey = privateKey
        self.nameCertVerify = nameCertVerify
        self.realityPublicKey = realityPublicKey
        self.realityShortId = realityShortId
        self.realityMlkem = realityMlkem
        self.wsPath = wsPath
        self.wsHost = wsHost
        self.wsMaxEarlyData = wsMaxEarlyData
        self.wsEarlyDataHeaderName = wsEarlyDataHeaderName
        self.httpMethod = httpMethod
        self.httpPath = httpPath
        self.h2Host = h2Host
        self.h2Path = h2Path
        self.grpcServiceName = grpcServiceName
        self.xhttpPath = xhttpPath
        self.xhttpHost = xhttpHost
        self.ssrProtocol = ssrProtocol
        self.ssrObfs = ssrObfs
        self.ssrProtocolParam = ssrProtocolParam
        self.ssrObfsParam = ssrObfsParam
        self.snellPsk = snellPsk
        self.snellVersion = snellVersion
        self.snellReuse = snellReuse
        self.snellObfsMode = snellObfsMode
        self.snellObfsHost = snellObfsHost
        self.mieruTransport = mieruTransport
        self.mieruMultiplexing = mieruMultiplexing
        self.mieruHandshakeMode = mieruHandshakeMode
        self.mieruTrafficPattern = mieruTrafficPattern
        self.sshPrivateKey = sshPrivateKey
        self.sshPrivateKeyPassphrase = sshPrivateKeyPassphrase
        self.sshHostKey = sshHostKey
        self.sshHostKeyAlgorithms = sshHostKeyAlgorithms
        self.wgPrivateKey = wgPrivateKey
        self.wgPublicKey = wgPublicKey
        self.wgPreSharedKey = wgPreSharedKey
        self.wgIp = wgIp
        self.wgIpv6 = wgIpv6
        self.wgAllowedIps = wgAllowedIps
        self.wgMtu = wgMtu
        self.wgDns = wgDns
        self.wgPersistentKeepalive = wgPersistentKeepalive
        self.wgRefreshServerIpInterval = wgRefreshServerIpInterval
        self.wgRemoteDnsResolve = wgRemoteDnsResolve
        self.wgClaims = wgClaims
        self.wgHomeSubnetDismissed = wgHomeSubnetDismissed
        self.congestionController = congestionController
        self.sqQuicVersions = sqQuicVersions
        self.sqUp = sqUp
        self.sqDown = sqDown
        self.sqUdpOverStream = sqUdpOverStream
        self.tuicIp = tuicIp
        self.anytlsClientMetadata = anytlsClientMetadata
        self.anytlsDisableReuse = anytlsDisableReuse
    }

    static let types = ["ss", "vmess", "vless", "trojan", "socks5", "http", "hysteria2", "tuic", "openvpn",
                        "wireguard", "hysteria", "ssr", "snell", "mieru", "ssh", "shadowquic", "anytls", "direct", "reject"]

    /// Returns a copy retargeted at `newType`: common fields
    /// (name/server/port, dialer-proxy + CommonOpts, udp) are
    /// kept; type-specific fields that the new type does not
    /// read are cleared so a stale value can never leak into a
    /// different protocol's YAML (G29). Per-type defaults are
    /// filled in (vmess cipher=auto, alterId=0; mieru
    /// transport=TCP). OpenVPN's 21 ovpn* fields are cleared
    /// when leaving openvpn.
    func withType(_ newType: String) -> CustomProxy {
        var out = CustomProxy(
            id: id, name: name, type: newType, server: server, port: port,
            udp: udp, dialerProxy: dialerProxy, tfo: tfo, mptcp: mptcp,
            interfaceName: interfaceName, routingMark: routingMark,
            ipVersion: ipVersion)
        // Fields kept only when the new type reads them.
        switch newType {
        case "ss":
            out.password = password; out.cipher = cipher
            out.plugin = plugin; out.pluginMode = pluginMode
            out.pluginHost = pluginHost; out.pluginPath = pluginPath
            out.pluginTls = pluginTls; out.udpOverTcp = udpOverTcp
            out.ssClientFingerprint = ssClientFingerprint
        case "vmess":
            out.uuid = uuid
            out.cipher = cipher.isEmpty ? "auto" : cipher
            out.alterId = alterId ?? 0
            out.tls = tls; out.sni = sni; out.network = network
            out.alpn = alpn; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.clientFingerprint = clientFingerprint
            out.certificate = certificate; out.privateKey = privateKey
            out.nameCertVerify = nameCertVerify
            out.realityPublicKey = realityPublicKey; out.realityShortId = realityShortId
            out.realityMlkem = realityMlkem
            out.wsPath = wsPath; out.wsHost = wsHost; out.wsMaxEarlyData = wsMaxEarlyData
            out.wsEarlyDataHeaderName = wsEarlyDataHeaderName
            out.httpMethod = httpMethod; out.httpPath = httpPath
            out.h2Host = h2Host; out.h2Path = h2Path
            out.grpcServiceName = grpcServiceName
            out.xhttpPath = xhttpPath; out.xhttpHost = xhttpHost
        case "vless":
            out.uuid = uuid
            out.flow = flow; out.encryption = encryption
            out.tls = tls; out.sni = sni; out.network = network
            out.alpn = alpn; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.clientFingerprint = clientFingerprint
            out.certificate = certificate; out.privateKey = privateKey
            out.nameCertVerify = nameCertVerify
            out.realityPublicKey = realityPublicKey; out.realityShortId = realityShortId
            out.realityMlkem = realityMlkem
            out.wsPath = wsPath; out.wsHost = wsHost; out.wsMaxEarlyData = wsMaxEarlyData
            out.wsEarlyDataHeaderName = wsEarlyDataHeaderName
            out.httpMethod = httpMethod; out.httpPath = httpPath
            out.h2Host = h2Host; out.h2Path = h2Path
            out.grpcServiceName = grpcServiceName
            out.xhttpPath = xhttpPath; out.xhttpHost = xhttpHost
        case "trojan":
            out.password = password; out.sni = sni; out.network = network
            out.alpn = alpn; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.clientFingerprint = clientFingerprint
            out.certificate = certificate; out.privateKey = privateKey
            out.nameCertVerify = nameCertVerify
            out.realityPublicKey = realityPublicKey; out.realityShortId = realityShortId
            out.realityMlkem = realityMlkem
            out.wsPath = wsPath; out.wsHost = wsHost; out.wsMaxEarlyData = wsMaxEarlyData
            out.wsEarlyDataHeaderName = wsEarlyDataHeaderName
            out.grpcServiceName = grpcServiceName
            out.xhttpPath = xhttpPath; out.xhttpHost = xhttpHost
        case "socks5":
            out.username = username; out.password = password
            out.tlsEnabled = tlsEnabled; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.certificate = certificate
            out.privateKey = privateKey; out.nameCertVerify = nameCertVerify
        case "http":
            out.username = username; out.password = password
            out.tlsEnabled = tlsEnabled; out.sni = sni; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.certificate = certificate
            out.privateKey = privateKey; out.nameCertVerify = nameCertVerify
            out.httpHeaders = httpHeaders
        case "hysteria2":
            out.password = password; out.sni = sni; out.ports = ports
            out.hyObfs = hyObfs; out.hyObfsPassword = hyObfsPassword
            out.hyUp = hyUp; out.hyDown = hyDown; out.hyHopInterval = hyHopInterval
            out.alpn = alpn; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.clientFingerprint = clientFingerprint
            out.certificate = certificate; out.privateKey = privateKey
            out.nameCertVerify = nameCertVerify
        case "tuic":
            out.token = token; out.uuid = uuid; out.password = password
            out.sni = sni; out.tuicIp = tuicIp
            out.congestionController = congestionController
            out.alpn = alpn; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.clientFingerprint = clientFingerprint
            out.certificate = certificate; out.privateKey = privateKey
            out.nameCertVerify = nameCertVerify
        case "openvpn":
            out.password = password; out.cipher = cipher
            out.ovpnProto = ovpnProto; out.ovpnCa = ovpnCa; out.ovpnCert = ovpnCert
            out.ovpnKey = ovpnKey; out.ovpnTlsAuth = ovpnTlsAuth
            out.ovpnTlsCrypt = ovpnTlsCrypt; out.ovpnTlsCryptV2 = ovpnTlsCryptV2
            out.ovpnKeyDirection = ovpnKeyDirection; out.ovpnUsername = ovpnUsername
            out.ovpnDataCiphers = ovpnDataCiphers
            out.ovpnDataCiphersFallback = ovpnDataCiphersFallback
            out.ovpnAuth = ovpnAuth; out.ovpnCompLzo = ovpnCompLzo
            out.ovpnPing = ovpnPing; out.ovpnPingRestart = ovpnPingRestart
            out.ovpnTranWindow = ovpnTranWindow; out.ovpnHandshakeTimeout = ovpnHandshakeTimeout
            out.ovpnMtu = ovpnMtu; out.ovpnRemoteDnsResolve = ovpnRemoteDnsResolve
            out.ovpnDns = ovpnDns
        case "wireguard":
            out.server = server; out.port = port
            out.wgPrivateKey = wgPrivateKey; out.wgPublicKey = wgPublicKey
            out.wgPreSharedKey = wgPreSharedKey; out.wgIp = wgIp; out.wgIpv6 = wgIpv6
            out.wgAllowedIps = wgAllowedIps; out.wgMtu = wgMtu; out.wgDns = wgDns
            out.wgPersistentKeepalive = wgPersistentKeepalive
            out.wgRefreshServerIpInterval = wgRefreshServerIpInterval
            out.wgRemoteDnsResolve = wgRemoteDnsResolve
            out.wgExtraPeers = wgExtraPeers
            out.wgClaims = wgClaims
            out.wgHomeSubnetDismissed = wgHomeSubnetDismissed
            out.udp = true
        case "hysteria":
            out.ports = ports
            out.hysteriaUp = hysteriaUp; out.hysteriaDown = hysteriaDown
            out.hysteriaAuth = hysteriaAuth; out.hysteriaAuthStr = hysteriaAuthStr
            out.hysteriaObfs = hysteriaObfs; out.hysteriaObfsProtocol = hysteriaObfsProtocol
            out.hysteriaProtocol = hysteriaProtocol
            out.hysteriaHopInterval = hysteriaHopInterval
            out.sni = sni; out.alpn = alpn; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.clientFingerprint = clientFingerprint
            out.certificate = certificate; out.privateKey = privateKey
            out.nameCertVerify = nameCertVerify
        case "ssr":
            out.password = password; out.cipher = cipher
            out.ssrProtocol = ssrProtocol; out.ssrObfs = ssrObfs
            out.ssrProtocolParam = ssrProtocolParam; out.ssrObfsParam = ssrObfsParam
        case "snell":
            out.snellPsk = snellPsk; out.snellVersion = snellVersion
            out.snellReuse = snellReuse; out.snellObfsMode = snellObfsMode
            out.snellObfsHost = snellObfsHost
            out.clientFingerprint = clientFingerprint
        case "mieru":
            out.username = username; out.password = password; out.ports = ports
            out.mieruTransport = mieruTransport.isEmpty ? "TCP" : mieruTransport
            out.mieruMultiplexing = mieruMultiplexing
            out.mieruHandshakeMode = mieruHandshakeMode
            out.mieruTrafficPattern = mieruTrafficPattern
        case "ssh":
            out.username = username; out.password = password
            out.sshPrivateKey = sshPrivateKey
            out.sshPrivateKeyPassphrase = sshPrivateKeyPassphrase
            out.sshHostKey = sshHostKey; out.sshHostKeyAlgorithms = sshHostKeyAlgorithms
        case "shadowquic":
            out.username = username; out.password = password
            out.sni = sni; out.alpn = alpn
            out.congestionController = congestionController
            out.sqQuicVersions = sqQuicVersions; out.sqUp = sqUp; out.sqDown = sqDown
            out.sqUdpOverStream = sqUdpOverStream
        case "anytls":
            out.password = password; out.sni = sni
            out.anytlsClientMetadata = anytlsClientMetadata
            out.anytlsDisableReuse = anytlsDisableReuse
            out.alpn = alpn; out.skipCertVerify = skipCertVerify
            out.fingerprint = fingerprint; out.clientFingerprint = clientFingerprint
            out.certificate = certificate; out.privateKey = privateKey
            out.nameCertVerify = nameCertVerify
        case "direct", "reject":
            break
        default:
            break
        }
        return out
    }

    /// Per-type required fields, mirroring the core's
    /// req_string / quarantine gates (parse.rs). The form's
    /// save gate uses this (G29); upstream's requiredKeys only
    /// drives "必填" hints, so the messages name the missing
    /// field instead of blocking silently. Returns the first
    /// missing field's display name, or nil when complete.
    /// `port` is required for every type except direct/reject
    /// and wireguard (peers may carry their own port — but the
    /// form's single-peer shape always needs one, so wireguard
    /// still requires it here) and hysteria/hysteria2/mieru
    /// (port OR ports/port-range suffices).
    func missingRequiredField() -> String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "field.name".l10n(zh: "名称") }
        switch type {
        case "direct", "reject":
            return nil
        case "ss":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if password.isEmpty { return "field.password".l10n(zh: "密码") }
            if cipher.isEmpty { return "field.cipher".l10n(zh: "加密方式") }
        case "vmess":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if uuid.isEmpty { return "UUID" }
            if cipher.isEmpty { return "field.cipher".l10n(zh: "加密方式") }
        case "vless":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if uuid.isEmpty { return "UUID" }
        case "trojan", "anytls":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if password.isEmpty { return "field.password".l10n(zh: "密码") }
        case "socks5", "http", "shadowquic":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
        case "hysteria2":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 && ports.isEmpty { return "field.portOrRange".l10n(zh: "端口或端口范围") }
            if password.isEmpty { return "field.password".l10n(zh: "密码") }
        case "tuic":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if token.isEmpty && (uuid.isEmpty || password.isEmpty) { return "field.tokenOrUUID".l10n(zh: "Token 或 UUID+密码") }
        case "openvpn":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if ovpnCa.isEmpty { return "field.ca".l10n(zh: "CA 证书") }
            if (ovpnCert.isEmpty || ovpnKey.isEmpty) && ovpnUsername.isEmpty { return "field.certOrUser".l10n(zh: "证书+密钥或用户名") }
        case "wireguard":
            if wgPrivateKey.isEmpty { return "field.privateKey".l10n(zh: "私钥") }
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if wireGuardExtraPeers.isEmpty && wgPublicKey.isEmpty { return "field.publicKey".l10n(zh: "公钥") }
            if wgIp.isEmpty && wgIpv6.isEmpty { return "field.ip".l10n(zh: "IP 地址") }
            if wireGuardExtraPeers.contains(where: { $0.server.isEmpty || $0.port <= 0 || $0.publicKey.isEmpty }) {
                return "field.extraPeers".l10n(zh: "额外 Peer 配置不完整")
            }
        case "hysteria":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 && ports.isEmpty { return "field.portOrRange".l10n(zh: "端口或端口范围") }
            if hysteriaUp.isEmpty { return "field.up".l10n(zh: "上行带宽") }
            if hysteriaDown.isEmpty { return "field.down".l10n(zh: "下行带宽") }
        case "ssr":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if password.isEmpty { return "field.password".l10n(zh: "密码") }
            if cipher.isEmpty { return "field.cipher".l10n(zh: "加密方式") }
            if ssrObfs.isEmpty { return "field.obfs".l10n(zh: "混淆") }
            if ssrProtocol.isEmpty { return "field.protocol".l10n(zh: "协议") }
        case "snell":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if snellPsk.isEmpty { return "PSK" }
        case "mieru":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 && ports.isEmpty { return "field.portOrRange".l10n(zh: "端口或端口范围") }
            if mieruTransport.isEmpty { return "field.transport".l10n(zh: "传输协议") }
            if username.isEmpty { return "field.username".l10n(zh: "用户名") }
            if password.isEmpty { return "field.password".l10n(zh: "密码") }
        case "ssh":
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
            if username.isEmpty { return "field.username".l10n(zh: "用户名") }
        default:
            if server.isEmpty { return "field.server".l10n(zh: "服务器") }
            if port <= 0 { return "field.port".l10n(zh: "端口") }
        }
        return nil
    }

    /// OpenVPN ciphers the core accepts (openvpn.rs
    /// OPENVPN_CIPHERS). Empty = core default AES-128-GCM.
    static let openvpnCiphers = ["AES-128-GCM", "AES-192-GCM", "AES-256-GCM",
                                  "AES-128-CBC", "AES-192-CBC", "AES-256-CBC",
                                  "CHACHA20-POLY1305"]
    /// OpenVPN auth digests the core accepts (OPENVPN_AUTHS).
    /// Empty = core default SHA256.
    static let openvpnAuths = ["MD5", "SHA1", "SHA256", "SHA384", "SHA512"]

    /// The YAML mapping for this proxy, as it appears under
    /// `proxies:` in the profile (2-space indent, list item).
    func yamlLines() -> [String] {
        var lines: [String] = ["  - name: \(Self.quote(name))", "    type: \(type)"]
        // direct/reject carry no server/port in the core.
        if type != "direct" && type != "reject" {
            if !server.isEmpty { lines.append("    server: \(Self.quote(server))") }
            if port > 0 { lines.append("    port: \(port)") }
        }
        switch type {
        case "ss":
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !cipher.isEmpty { lines.append("    cipher: \(Self.quote(cipher))") }
            if !plugin.isEmpty {
                lines.append("    plugin: \(Self.quote(plugin))")
                if !pluginMode.isEmpty || !pluginHost.isEmpty || !pluginPath.isEmpty || pluginTls {
                    lines.append("    plugin-opts:")
                    if !pluginMode.isEmpty { lines.append("      mode: \(Self.quote(pluginMode))") }
                    if !pluginHost.isEmpty { lines.append("      host: \(Self.quote(pluginHost))") }
                    if !pluginPath.isEmpty { lines.append("      path: \(Self.quote(pluginPath))") }
                    if pluginTls { lines.append("      tls: true") }
                }
            }
            if udpOverTcp { lines.append("    udp-over-tcp: true") }
            if !ssClientFingerprint.isEmpty { lines.append("    client-fingerprint: \(Self.quote(ssClientFingerprint))") }
        case "vmess":
            if !uuid.isEmpty { lines.append("    uuid: \(Self.quote(uuid))") }
            if let alterId { lines.append("    alterId: \(alterId)") }
            if !cipher.isEmpty { lines.append("    cipher: \(Self.quote(cipher))") }
            if tls { lines.append("    tls: true") }
            if !sni.isEmpty { lines.append("    servername: \(Self.quote(sni))") }
            if !network.isEmpty { lines.append("    network: \(network)") }
            lines.append(contentsOf: transportLines())
            lines.append(contentsOf: tlsOptionLines())
        case "vless":
            if !uuid.isEmpty { lines.append("    uuid: \(Self.quote(uuid))") }
            if !flow.isEmpty { lines.append("    flow: \(Self.quote(flow))") }
            if !encryption.isEmpty { lines.append("    encryption: \(Self.quote(encryption))") }
            if tls { lines.append("    tls: true") }
            if !sni.isEmpty { lines.append("    servername: \(Self.quote(sni))") }
            if !network.isEmpty { lines.append("    network: \(network)") }
            lines.append(contentsOf: transportLines())
            lines.append(contentsOf: tlsOptionLines())
        case "trojan":
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !sni.isEmpty { lines.append("    sni: \(Self.quote(sni))") }
            if !network.isEmpty { lines.append("    network: \(network)") }
            lines.append(contentsOf: transportLines())
            lines.append(contentsOf: tlsOptionLines())
        case "socks5":
            if !username.isEmpty { lines.append("    username: \(Self.quote(username))") }
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if tlsEnabled { lines.append("    tls: true") }
            // NOTE: socks5 does NOT read `sni` (parse.rs forces
            // server_name empty) — no sni line here, unlike http.
            lines.append(contentsOf: tlsOptionLines(plain: true))
        case "http":
            if !username.isEmpty { lines.append("    username: \(Self.quote(username))") }
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if tlsEnabled { lines.append("    tls: true") }
            if !sni.isEmpty { lines.append("    sni: \(Self.quote(sni))") }
            lines.append(contentsOf: tlsOptionLines(plain: true))
            lines.append(contentsOf: headersLines())
        case "hysteria2":
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !sni.isEmpty { lines.append("    sni: \(Self.quote(sni))") }
            // `ports:` is a string ("20000-30000" / "8080,8081");
            // when set, `port:` may be omitted (the `port > 0`
            // gate above already skips it) — the core accepts
            // ports alone.
            if !ports.isEmpty { lines.append("    ports: \(Self.quote(ports))") }
            if !hyObfs.isEmpty { lines.append("    obfs: \(Self.quote(hyObfs))") }
            if !hyObfsPassword.isEmpty { lines.append("    obfs-password: \(Self.quote(hyObfsPassword))") }
            if !hyUp.isEmpty { lines.append("    up: \(Self.quote(hyUp))") }
            if !hyDown.isEmpty { lines.append("    down: \(Self.quote(hyDown))") }
            if !hyHopInterval.isEmpty { lines.append("    hop-interval: \(Self.quote(hyHopInterval))") }
            lines.append(contentsOf: tlsOptionLines())
        case "tuic":
            // Token OR (uuid + password) — the core quarantines
            // a node that has neither.
            if !token.isEmpty { lines.append("    token: \(Self.quote(token))") }
            if !uuid.isEmpty { lines.append("    uuid: \(Self.quote(uuid))") }
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !sni.isEmpty { lines.append("    sni: \(Self.quote(sni))") }
            if !tuicIp.isEmpty { lines.append("    ip: \(Self.quote(tuicIp))") }
            if !congestionController.isEmpty { lines.append("    congestion-controller: \(Self.quote(congestionController))") }
            lines.append(contentsOf: tlsOptionLines())
        case "wireguard":
            if !wgPrivateKey.isEmpty { lines.append("    private-key: \(Self.quote(WireGuardInjection.normalizedKey(wgPrivateKey) ?? wgPrivateKey))") }
            if wireGuardExtraPeers.isEmpty {
                if !wgPublicKey.isEmpty { lines.append("    public-key: \(Self.quote(WireGuardInjection.normalizedKey(wgPublicKey) ?? wgPublicKey))") }
                if !wgPreSharedKey.isEmpty { lines.append("    pre-shared-key: \(Self.quote(WireGuardInjection.normalizedKey(wgPreSharedKey) ?? wgPreSharedKey))") }
                if !wgIp.isEmpty { lines.append("    ip: \(Self.quote(wgIp))") }
                if !wgIpv6.isEmpty { lines.append("    ipv6: \(Self.quote(wgIpv6))") }
                lines.append(contentsOf: Self.listLines("allowed-ips", wgAllowedIps))
            } else {
                if !wgIp.isEmpty { lines.append("    ip: \(Self.quote(wgIp))") }
                if !wgIpv6.isEmpty { lines.append("    ipv6: \(Self.quote(wgIpv6))") }
                lines.append("    peers:")
                let peers = [WGPear(server: server, port: port, publicKey: wgPublicKey,
                                    preSharedKey: wgPreSharedKey, allowedIps: wgAllowedIps)] + wireGuardExtraPeers
                for peer in WireGuardInjection.peersForCore(peers, allowedIPs: \.allowedIps) {
                    lines.append("      - server: \(Self.quote(peer.server))")
                    lines.append("        port: \(peer.port)")
                    if !peer.publicKey.isEmpty { lines.append("        public-key: \(Self.quote(WireGuardInjection.normalizedKey(peer.publicKey) ?? peer.publicKey))") }
                    if !peer.preSharedKey.isEmpty { lines.append("        pre-shared-key: \(Self.quote(WireGuardInjection.normalizedKey(peer.preSharedKey) ?? peer.preSharedKey))") }
                    if !peer.allowedIps.isEmpty {
                        lines.append("        allowed-ips:")
                        for ip in peer.allowedIps { lines.append("          - \(Self.quote(ip))") }
                    }
                }
            }
            if let wgMtu { lines.append("    mtu: \(wgMtu)") }
            lines.append(contentsOf: Self.listLines("dns", wgDns))
            if let wgPersistentKeepalive { lines.append("    persistent-keepalive: \(wgPersistentKeepalive)") }
            if let interval = WireGuardInjection.refreshInterval(
                explicit: wgRefreshServerIpInterval,
                servers: [server] + wireGuardExtraPeers.map(\.server)) {
                lines.append("    refresh-server-ip-interval: \(interval)")
            }
            if wgRemoteDnsResolve { lines.append("    remote-dns-resolve: true") }
        case "hysteria":
            if !ports.isEmpty { lines.append("    ports: \(Self.quote(ports))") }
            if !hysteriaProtocol.isEmpty { lines.append("    protocol: \(Self.quote(hysteriaProtocol))") }
            if !hysteriaObfsProtocol.isEmpty { lines.append("    obfs-protocol: \(Self.quote(hysteriaObfsProtocol))") }
            if !hysteriaUp.isEmpty { lines.append("    up: \(Self.quote(hysteriaUp))") }
            if !hysteriaDown.isEmpty { lines.append("    down: \(Self.quote(hysteriaDown))") }
            if !hysteriaAuth.isEmpty { lines.append("    auth: \(Self.quote(hysteriaAuth))") }
            if !hysteriaAuthStr.isEmpty { lines.append("    auth-str: \(Self.quote(hysteriaAuthStr))") }
            if !hysteriaObfs.isEmpty { lines.append("    obfs: \(Self.quote(hysteriaObfs))") }
            if !sni.isEmpty { lines.append("    sni: \(Self.quote(sni))") }
            lines.append(contentsOf: tlsOptionLines())
        case "ssr":
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !cipher.isEmpty { lines.append("    cipher: \(Self.quote(cipher))") }
            if !ssrObfs.isEmpty { lines.append("    obfs: \(Self.quote(ssrObfs))") }
            if !ssrObfsParam.isEmpty { lines.append("    obfs-param: \(Self.quote(ssrObfsParam))") }
            if !ssrProtocol.isEmpty { lines.append("    protocol: \(Self.quote(ssrProtocol))") }
            if !ssrProtocolParam.isEmpty { lines.append("    protocol-param: \(Self.quote(ssrProtocolParam))") }
        case "snell":
            if !snellPsk.isEmpty { lines.append("    psk: \(Self.quote(snellPsk))") }
            if let snellVersion { lines.append("    version: \(snellVersion)") }
            if snellReuse { lines.append("    reuse: true") }
            if !clientFingerprint.isEmpty { lines.append("    client-fingerprint: \(Self.quote(clientFingerprint))") }
            if !snellObfsMode.isEmpty || !snellObfsHost.isEmpty {
                lines.append("    obfs-opts:")
                if !snellObfsMode.isEmpty { lines.append("      mode: \(Self.quote(snellObfsMode))") }
                if !snellObfsHost.isEmpty { lines.append("      host: \(Self.quote(snellObfsHost))") }
            }
        case "mieru":
            if !mieruTransport.isEmpty { lines.append("    transport: \(Self.quote(mieruTransport))") }
            if !username.isEmpty { lines.append("    username: \(Self.quote(username))") }
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !ports.isEmpty { lines.append("    port-range: \(Self.quote(ports))") }
            if !mieruMultiplexing.isEmpty { lines.append("    multiplexing: \(Self.quote(mieruMultiplexing))") }
            if !mieruHandshakeMode.isEmpty { lines.append("    handshake-mode: \(Self.quote(mieruHandshakeMode))") }
            if !mieruTrafficPattern.isEmpty { lines.append("    traffic-pattern: \(Self.quote(mieruTrafficPattern))") }
        case "ssh":
            if !username.isEmpty { lines.append("    username: \(Self.quote(username))") }
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            lines.append(contentsOf: Self.blockLines("private-key", value: sshPrivateKey))
            if !sshPrivateKeyPassphrase.isEmpty { lines.append("    private-key-passphrase: \(Self.quote(sshPrivateKeyPassphrase))") }
            lines.append(contentsOf: Self.listLines("host-key", sshHostKey))
            lines.append(contentsOf: Self.listLines("host-key-algorithms", sshHostKeyAlgorithms))
        case "shadowquic":
            if !username.isEmpty { lines.append("    username: \(Self.quote(username))") }
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !sni.isEmpty { lines.append("    sni: \(Self.quote(sni))") }
            lines.append(contentsOf: Self.listLines("alpn", alpn))
            lines.append(contentsOf: Self.listLines("quic-versions", sqQuicVersions))
            if sqUdpOverStream { lines.append("    udp-over-stream: true") }
            if !congestionController.isEmpty { lines.append("    congestion-controller: \(Self.quote(congestionController))") }
            if !sqUp.isEmpty { lines.append("    up: \(Self.quote(sqUp))") }
            if !sqDown.isEmpty { lines.append("    down: \(Self.quote(sqDown))") }
        case "anytls":
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !sni.isEmpty { lines.append("    sni: \(Self.quote(sni))") }
            if !anytlsClientMetadata.isEmpty { lines.append("    client-metadata: \(Self.quote(anytlsClientMetadata))") }
            if anytlsDisableReuse { lines.append("    disable-reuse: true") }
            lines.append(contentsOf: tlsOptionLines())
        case "openvpn":
            // Core crates/config/src/proxy/openvpn.rs: proto udp
            // (default) / tcp; `ca` is inline PEM and REQUIRED;
            // cert+key together, or a username (auth-user-pass),
            // is REQUIRED — both are checked by validate.proxies
            // before save, so a bad node never reaches the
            // profile silently. Only non-default values are
            // emitted (0 durations / mtu = core default).
            if ovpnProto.lowercased() == "tcp" { lines.append("    proto: tcp") }
            lines.append(contentsOf: Self.blockLines("ca", value: ovpnCa))
            lines.append(contentsOf: Self.blockLines("cert", value: ovpnCert))
            lines.append(contentsOf: Self.blockLines("key", value: ovpnKey))
            lines.append(contentsOf: Self.blockLines("tls-auth", value: ovpnTlsAuth))
            lines.append(contentsOf: Self.blockLines("tls-crypt", value: ovpnTlsCrypt))
            lines.append(contentsOf: Self.blockLines("tls-crypt-v2", value: ovpnTlsCryptV2))
            if ovpnKeyDirection == "0" || ovpnKeyDirection == "1" {
                lines.append("    key-direction: \(ovpnKeyDirection)")
            }
            if !ovpnUsername.isEmpty { lines.append("    username: \(Self.quote(ovpnUsername))") }
            if !password.isEmpty { lines.append("    password: \(Self.quote(password))") }
            if !cipher.isEmpty { lines.append("    cipher: \(cipher)") }
            let dataCiphers = Self.splitList(ovpnDataCiphers)
            if !dataCiphers.isEmpty {
                lines.append("    data-ciphers:")
                for item in dataCiphers { lines.append("      - \(Self.quote(item))") }
            }
            if !ovpnDataCiphersFallback.isEmpty { lines.append("    data-ciphers-fallback: \(Self.quote(ovpnDataCiphersFallback))") }
            if !ovpnAuth.isEmpty { lines.append("    auth: \(ovpnAuth)") }
            if ovpnCompLzo { lines.append("    comp-lzo: yes") }
            if ovpnPing > 0 { lines.append("    ping: \(ovpnPing)") }
            if ovpnPingRestart > 0 { lines.append("    ping-restart: \(ovpnPingRestart)") }
            if ovpnTranWindow > 0 { lines.append("    tran-window: \(ovpnTranWindow)") }
            if ovpnHandshakeTimeout > 0 { lines.append("    handshake-timeout: \(ovpnHandshakeTimeout)") }
            if ovpnMtu > 0 { lines.append("    mtu: \(ovpnMtu)") }
            if ovpnRemoteDnsResolve { lines.append("    remote-dns-resolve: true") }
            let dns = Self.splitCommaList(ovpnDns)
            if !dns.isEmpty {
                lines.append("    dns:")
                for item in dns { lines.append("      - \(Self.quote(item))") }
            }
        case "direct", "reject":
            break
        default:
            break
        }
        // CommonOpts (parse.rs common_opts) — every real proxy
        // type reads these; direct/reject do not.
        if type != "direct" && type != "reject" {
            lines.append(contentsOf: commonLines())
        }
        // OpenVPN and WireGuard nodes always carry UDP (core warns
        // for OpenVPN `udp: false`; WireGuard carries its own UDP
        // traffic and the route drops UDP when the node says false).
        if udp || type == "openvpn" || type == "wireguard" { lines.append("    udp: true") }
        return lines
    }

    /// CommonOpts lines (parse.rs common_opts): tfo / mptcp /
    /// interface-name / routing-mark / ip-version / dialer-proxy.
    func commonLines() -> [String] {
        var out: [String] = []
        if tfo { out.append("    tfo: true") }
        if mptcp { out.append("    mptcp: true") }
        if !interfaceName.isEmpty { out.append("    interface-name: \(Self.quote(interfaceName))") }
        if let routingMark { out.append("    routing-mark: \(routingMark)") }
        if !ipVersion.isEmpty { out.append("    ip-version: \(ipVersion)") }
        if !dialerProxy.isEmpty { out.append("    dialer-proxy: \(Self.quote(dialerProxy))") }
        return out
    }

    /// TlsOpts lines (parse/tls.rs tls_fields). `plain` is the
    /// socks5/http shape (plain_tls): no alpn, no
    /// client-fingerprint, no reality — the core IGNORES those
    /// keys there, so they are not emitted.
    func tlsOptionLines(plain: Bool = false) -> [String] {
        var out: [String] = []
        if !plain {
            out.append(contentsOf: Self.listLines("alpn", alpn))
        }
        if skipCertVerify { out.append("    skip-cert-verify: true") }
        if !fingerprint.isEmpty { out.append("    fingerprint: \(Self.quote(fingerprint))") }
        out.append(contentsOf: Self.blockLines("certificate", value: certificate))
        out.append(contentsOf: Self.blockLines("private-key", value: privateKey))
        if !nameCertVerify.isEmpty { out.append("    name-cert-verify: \(Self.quote(nameCertVerify))") }
        if !plain {
            if !clientFingerprint.isEmpty { out.append("    client-fingerprint: \(Self.quote(clientFingerprint))") }
            if !realityPublicKey.isEmpty {
                out.append("    reality-opts:")
                out.append("      public-key: \(Self.quote(realityPublicKey))")
                if !realityShortId.isEmpty { out.append("      short-id: \(Self.quote(realityShortId))") }
                if realityMlkem { out.append("      support-x25519mlkem768: true") }
            }
        }
        return out
    }

    /// Transport sub-option blocks (parse.rs transport): the
    /// block emitted depends on `network`. NOTE: top-level
    /// `ws-path` / `ws-headers` are IGNORED by the core ("it was
    /// removed; write ws-opts.path") — always the nested blocks.
    func transportLines() -> [String] {
        var out: [String] = []
        switch network.lowercased() {
        case "ws", "httpupgrade":
            if !wsPath.isEmpty || !wsHost.isEmpty || wsMaxEarlyData != nil || !wsEarlyDataHeaderName.isEmpty {
                out.append("    ws-opts:")
                if !wsPath.isEmpty { out.append("      path: \(Self.quote(wsPath))") }
                if !wsHost.isEmpty {
                    out.append("      headers:")
                    out.append("        Host: \(Self.quote(wsHost))")
                }
                if let wsMaxEarlyData { out.append("      max-early-data: \(wsMaxEarlyData)") }
                if !wsEarlyDataHeaderName.isEmpty { out.append("      early-data-header-name: \(Self.quote(wsEarlyDataHeaderName))") }
            }
        case "grpc":
            if !grpcServiceName.isEmpty {
                out.append("    grpc-opts:")
                out.append("      grpc-service-name: \(Self.quote(grpcServiceName))")
            }
        case "h2":
            if !h2Host.isEmpty || !h2Path.isEmpty {
                out.append("    h2-opts:")
                if !h2Host.isEmpty {
                    out.append("      host:")
                    for host in h2Host { out.append("        - \(Self.quote(host))") }
                }
                if !h2Path.isEmpty { out.append("      path: \(Self.quote(h2Path))") }
            }
        case "http":
            if !httpMethod.isEmpty || !httpPath.isEmpty {
                out.append("    http-opts:")
                if !httpMethod.isEmpty { out.append("      method: \(Self.quote(httpMethod))") }
                if !httpPath.isEmpty {
                    out.append("      path:")
                    for path in httpPath { out.append("        - \(Self.quote(path))") }
                }
            }
        case "xhttp":
            if !xhttpPath.isEmpty || !xhttpHost.isEmpty {
                out.append("    xhttp-opts:")
                if !xhttpPath.isEmpty { out.append("      path: \(Self.quote(xhttpPath))") }
                if !xhttpHost.isEmpty { out.append("      host: \(Self.quote(xhttpHost))") }
            }
        default:
            break
        }
        return out
    }

    /// http `headers:` map, from "Key: value" lines.
    func headersLines() -> [String] {
        let pairs = Self.parseHeaderLines(httpHeaders)
        guard !pairs.isEmpty else { return [] }
        var out = ["    headers:"]
        for (key, value) in pairs { out.append("      \(key): \(Self.quote(value))") }
        return out
    }

    /// Split "Key: value" lines into (key, value) pairs; lines
    /// without a colon are dropped.
    static func parseHeaderLines(_ text: String) -> [(String, String)] {
        text.components(separatedBy: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { return nil }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : (key, value)
        }
    }

    /// A `key:` + `  - item` block for a non-empty string list.
    static func listLines(_ key: String, _ values: [String]) -> [String] {
        guard !values.isEmpty else { return [] }
        var out = ["    \(key):"]
        for item in values { out.append("      - \(Self.quote(item))") }
        return out
    }

    /// A multi-line value as a YAML literal block scalar
    /// (`key: |-` + indented lines). `quote()` would double-quote
    /// it, and YAML folds the newlines inside double quotes to
    /// spaces — which corrupts PEM blocks (ca/cert/key,
    /// tls-auth, tls-crypt, tls-crypt-v2). The `|-` form keeps
    /// every line verbatim; the core reads the exact text back.
    static func blockLines(_ key: String, value: String) -> [String] {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var out = ["    \(key): |-"]
        for line in trimmed.components(separatedBy: "\n") {
            out.append("      \(line.trimmingCharacters(in: .whitespaces))")
        }
        return out
    }

    /// Split a comma- or colon-separated list field
    /// (data-ciphers) into trimmed non-empty items. The core
    /// splits data-ciphers on ':' too, so both separators are
    /// accepted on input.
    static func splitList(_ value: String) -> [String] {
        value.components(separatedBy: CharacterSet(charactersIn: ",:"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Split a comma-separated list field (dns) into trimmed
    /// non-empty items. DNS entries KEEP their colons: IPv6
    /// literals, `host:port`, `tcp://host:port` are all valid
    /// core DNS forms (remote_dns) — splitting on ':' would
    /// shred them into junk. data-ciphers uses splitList, where
    /// the core itself splits on ':' too.
    static func splitCommaList(_ value: String) -> [String] {
        value.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Quote a YAML scalar when it needs it (special characters,
    /// leading/trailing spaces, or a value that would parse as a
    /// non-string).
    static func quote(_ value: String) -> String {
        let needsQuotes = value.isEmpty
            || value != value.trimmingCharacters(in: .whitespaces)
            || value.contains(": ") || value.contains(" #")
            || value.hasPrefix("-") || value.hasPrefix("#")
            || value.hasPrefix("\"") || value.hasPrefix("'")
            || value.contains("\n")
            || ["true", "false", "null", "~", "yes", "no", "on", "off"].contains(value.lowercased())
            || Int(value) != nil || Double(value) != nil
        guard needsQuotes else { return value }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

final class CustomProxyStore: ObservableObject {
    @Published var proxies: [CustomProxy] = []
    /// Per-group filter overrides: group name -> filter expression.
    /// Per-group filter overrides: group name -> filter expression.
    @Published var filterOverrides: [String: String] = [:]

    /// Full node definitions added from the 代理 page ("添加到本地
    /// 节点", FlClash addToLocalProxies): the definition as the core
    /// wrote it (proxy.definition), kept whole — ws-opts, grpc-opts,
    /// reality-opts, flow, alpn — so the baked node behaves exactly
    /// like the original. The form proxies above are a subset (name /
    /// server / port / uuid / password / cipher / tls / sni /
    /// network / udp) and cannot express those keys, so definitions
    /// live here instead of being squeezed into CustomProxy.
    @Published var rawProxies: [JSONValue] = []

    static let beginMarker = "# concord-ios 自定义代理 开始"
    static let endMarker = "# concord-ios 自定义代理 结束"

    private var proxiesURL: URL? {
        ConfigStore.sharedFileURL(name: ConfigStore.customProxiesFileName)
    }

    private var filtersURL: URL? {
        ConfigStore.sharedFileURL(name: ConfigStore.filterOverridesFileName)
    }

    private var rawProxiesURL: URL? {
        ConfigStore.sharedFileURL(name: ConfigStore.rawProxiesFileName)
    }

    init() { load() }

    func load() {
        if let url = proxiesURL,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([CustomProxy].self, from: data) {
            proxies = decoded
        }
        if let url = filtersURL,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            filterOverrides = decoded
        }
        if let url = rawProxiesURL,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([JSONValue].self, from: data) {
            rawProxies = decoded
        }
    }

    func save() throws {
        if let url = proxiesURL {
            let data = try JSONEncoder().encode(proxies)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        if let url = filtersURL {
            let data = try JSONEncoder().encode(filterOverrides)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        if let url = rawProxiesURL {
            let data = try JSONEncoder().encode(rawProxies)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        NotificationCenter.default.post(name: .customProxyStoreDidChange, object: self)
    }

    /// Append imported node definitions to the raw store (v0.2.147,
    /// upstream CustomProfileImport proxies): definitions the
    /// importer already deduped and renamed, so this only guards
    /// against a double save (same name already held) before
    /// writing. The definitions bake verbatim into the active
    /// profile's `proxies:` section via bakeCurrent.
    func addRawProxies(_ definitions: [JSONValue]) {
        guard !definitions.isEmpty else { return }
        var changed = false
        for definition in definitions {
            guard case .object(let dict) = definition,
                  case .string(let name) = dict["name"], !name.isEmpty else { continue }
            guard !rawProxies.contains(where: {
                guard case .object(let held) = $0,
                      case .string(let heldName) = held["name"] else { return false }
                return heldName == name
            }) else { continue }
            rawProxies.append(definition)
            changed = true
        }
        if changed { try? save() }
    }

    /// WireGuard node names currently held by the local store
    /// (form proxies + raw definitions), used for conflict detection
    /// against subscription nodes and routing filtering.
    static func wireGuardNodeNames(in store: CustomProxyStore) -> [String] {
        var out: [String] = []
        for proxy in store.proxies where proxy.type == "wireguard" && !proxy.name.isEmpty {
            if !out.contains(proxy.name) { out.append(proxy.name) }
        }
        for raw in store.rawProxies {
            guard case .object(let dict) = raw,
                  case .string(let type)? = dict["type"], type == "wireguard",
                  case .string(let name)? = dict["name"], !name.isEmpty else { continue }
            if !out.contains(name) { out.append(name) }
        }
        return out
    }

    /// Valid WireGuard node names that should reach the core, plus
    /// per-node warnings for invalid stored nodes (skipped instead of
    /// blocking the other nodes).
    static func usableWireGuardNodes(in store: CustomProxyStore) -> (names: [String], warnings: [String]) {
        var names: [String] = []
        var warnings: [String] = []
        var invalidNames = Set<String>()
        for proxy in store.proxies where proxy.type == "wireguard" {
            if let problem = validateWireGuardProxy(proxy) {
                let label = proxy.name.isEmpty ? "wg.error.unnamed".l10n(zh: "未命名节点") : proxy.name
                warnings.append("wg.error.nodeSkipped".l10n(zh: "WireGuard 节点「%1$@」无效：%2$@，已跳过", label, problem))
                if !proxy.name.isEmpty { invalidNames.insert(proxy.name) }
                continue
            }
            if !proxy.name.isEmpty && !names.contains(proxy.name) { names.append(proxy.name) }
        }
        for raw in store.rawProxies {
            guard case .object(let dict) = raw,
                  case .string(let type)? = dict["type"], type == "wireguard",
                  case .string(let name)? = dict["name"], !name.isEmpty else { continue }
            if invalidNames.contains(name) || names.contains(name) { continue }
            if !usableRaw(raw) {
                warnings.append("wg.error.nodeIncomplete".l10n(zh: "WireGuard 节点「%@」无效：配置不完整，已跳过", name))
                invalidNames.insert(name)
                continue
            }
            names.append(name)
        }
        return (names, warnings)
    }

    /// The check the extension makes before it injects a raw node.
    private static func usableRaw(_ raw: JSONValue) -> Bool {
        guard let data = try? JSONEncoder().encode(raw),
              let definition = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return WireGuardInjection.usableRawDefinition(definition)
    }

    /// Why an edit of a raw node must not be saved: the core would lose a node that
    /// works now, and the traffic it carries would go direct. One that is already
    /// incomplete can still be edited.
    static func rawWireGuardProblem(_ edited: JSONValue, replacing current: JSONValue) -> String? {
        usableRaw(edited) || !usableRaw(current) ? nil : String(format: "wg.error.incomplete".l10n, "AllowedIPs")
    }

    /// Names already taken by local proxies (form + raw), for
    /// deduplicating a saved WireGuard node.
    static func existingLocalProxyNames(in store: CustomProxyStore) -> Set<String> {
        var names = Set(store.proxies.map(\.name))
        for raw in store.rawProxies {
            if case .object(let dict) = raw, case .string(let name) = dict["name"], !name.isEmpty {
                names.insert(name)
            }
        }
        return names
    }

    /// Find an existing local WireGuard node with the same private key,
    /// server and port as the draft. Used for the "already added" prompt;
    /// never log the key material.
    static func matchingWireGuardNode(for draft: WireGuardImport.Draft,
                                      in store: CustomProxyStore,
                                      excludingID: String? = nil) -> CustomProxy? {
        let draftKey = WireGuardInjection.normalizedKey(draft.proxy.wgPrivateKey)
            ?? draft.proxy.wgPrivateKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let server = draft.proxy.server.trimmingCharacters(in: .whitespacesAndNewlines)
        for proxy in store.proxies where proxy.type == "wireguard" && proxy.id != excludingID {
            let key = WireGuardInjection.normalizedKey(proxy.wgPrivateKey)
                ?? proxy.wgPrivateKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !draftKey.isEmpty, key == draftKey else { continue }
            guard proxy.server.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(server) == .orderedSame,
                proxy.port == draft.proxy.port else { continue }
            return proxy
        }
        return nil
    }

    /// The subnets to start from when `draft` updates `existing`: the ones it
    /// already has. A node that follows its AllowedIPs keeps following them.
    static func claimsForUpdate(of existing: CustomProxy, with draft: WireGuardImport.Draft) -> [String] {
        existing.wgClaims ?? WireGuardImport.claimsFromAllowedIPs(of: draft.proxy)
    }

    /// Deduplicated name in the existing `base`, `base-2`, … style
    /// used by the custom proxy form.
    static func uniqueLocalProxyName(_ base: String, existing: Set<String>, fallback: String = "WireGuard") -> String {
        let clean = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = clean.isEmpty ? fallback : clean
        guard existing.contains(stem) else { return stem }
        var index = 2
        while existing.contains("\(stem)-\(index)") { index += 1 }
        return "\(stem)-\(index)"
    }

    /// Validate + canonicalize a claims list. Empty entries are
    /// ignored; an all-empty list becomes nil (derive from
    /// AllowedIPs). Default routes are rejected because they mean
    /// "can take the rest", not a claim.
    static func normalizeWireGuardClaims(_ claims: [String]) -> (claims: [String]?, error: String?) {
        var out: [String] = []
        for raw in claims {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let result = WireGuardImport.normalizeClaim(trimmed)
            if let error = result.error { return (nil, error) }
            if let claim = result.claim, !out.contains(claim) { out.append(claim) }
        }
        return (out.isEmpty ? nil : out, nil)
    }

    /// Pure validation/rename step behind the draft save flow: turns
    /// a parsed draft + user-entered name + claims into the
    /// `CustomProxy` to store, or throws a Chinese error.
    static func wireGuardProxyForSaving(_ draft: WireGuardImport.Draft,
                                        name: String,
                                        claims: [String],
                                        existingNames: Set<String>,
                                        preserveName: Bool = false,
                                        fixedID: String? = nil) throws -> CustomProxy {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw WireGuardSaveError(message: "wg.error.nameEmpty".l10n(zh: "名称不能为空"))
        }
        if !NetworkRouting.validNodeName(clean) {
            throw WireGuardSaveError(message: "wg.error.nameChars".l10n(zh: "名称不能包含逗号或换行，请修改后重试"))
        }
        if WireGuardInjection.isBuiltinOutboundName(clean) {
            throw WireGuardSaveError(message: "wg.error.nameBuiltin".l10n(zh: "名称「%@」是内建出站名，请换一个名字", clean))
        }
        let normalized = normalizeWireGuardClaims(claims)
        if let error = normalized.error {
            throw WireGuardSaveError(message: error)
        }
        var proxy = draft.proxy
        if let fixedID { proxy.id = fixedID }
        proxy.type = "wireguard"
        proxy.udp = true
        proxy.name = preserveName ? clean : uniqueLocalProxyName(clean, existing: existingNames)
        // No subnets left is a choice too: nil would bring back the AllowedIPs.
        proxy.wgClaims = normalized.claims ?? (WireGuardImport.claimsFromAllowedIPs(of: proxy).isEmpty ? nil : [])
        func normalizedKey(_ value: String) -> String {
            value.isEmpty ? value : (WireGuardInjection.normalizedKey(value) ?? value)
        }
        proxy.wgPrivateKey = normalizedKey(proxy.wgPrivateKey)
        proxy.wgPublicKey = normalizedKey(proxy.wgPublicKey)
        proxy.wgPreSharedKey = normalizedKey(proxy.wgPreSharedKey)
        if let extras = proxy.wgExtraPeers {
            proxy.wgExtraPeers = extras.map { peer in
                var copy = peer
                copy.publicKey = normalizedKey(copy.publicKey)
                copy.preSharedKey = normalizedKey(copy.preSharedKey)
                return copy
            }
        }
        if let error = validateWireGuardProxy(proxy) {
            throw WireGuardSaveError(message: error)
        }
        return proxy
    }

    /// 本地校验 WireGuard 字段格式（不依赖核心，提示只点名字段，不含密钥内容）。
    static func wireGuardValidationError(_ proxy: CustomProxy) -> String? {
        let keyError = "wg.error.keyFormat".l10n(zh: "必须是解码后 32 字节的 Base64")
        if !proxy.wgPrivateKey.isEmpty && !WireGuardImport.isValidKey(proxy.wgPrivateKey) {
            return "wg.error.privateKey".l10n(zh: "私钥字段无效：%@", keyError)
        }
        if !proxy.wgPublicKey.isEmpty && !WireGuardImport.isValidKey(proxy.wgPublicKey) {
            return "wg.error.publicKey".l10n(zh: "公钥字段无效：%@", keyError)
        }
        if !proxy.wgPreSharedKey.isEmpty && !WireGuardImport.isValidKey(proxy.wgPreSharedKey) {
            return "wg.error.presharedKey".l10n(zh: "预共享密钥字段无效：%@", keyError)
        }
        for raw in proxy.wgAllowedIps where !WireGuardImport.isValidAddressOrCIDR(raw) {
            return "wg.error.allowedIPs".l10n(zh: "AllowedIPs 字段无效：「%@」不是合法的 IP 或 CIDR", raw)
        }
        if !proxy.wgIp.isEmpty && !WireGuardImport.isValidAddressOrCIDR(proxy.wgIp) {
            return "wg.error.address".l10n(zh: "本机地址字段无效：「%@」不是合法的 IP 或 CIDR", proxy.wgIp)
        }
        if !proxy.wgIpv6.isEmpty && !WireGuardImport.isValidAddressOrCIDR(proxy.wgIpv6) {
            return "wg.error.address".l10n(zh: "本机地址字段无效：「%@」不是合法的 IP 或 CIDR", proxy.wgIpv6)
        }
        if !WireGuardImport.isValidHost(proxy.server) {
            return "wg.error.host".l10n(zh: "服务器主机名字段无效：不能为空，也不能包含空格或逗号")
        }
        if !(1...65535).contains(proxy.port) {
            return "wg.error.port".l10n(zh: "端口字段无效：必须在 1–65535 之间")
        }
        for (index, peer) in proxy.wireGuardExtraPeers.enumerated() {
            let n = index + 2
            if !peer.publicKey.isEmpty && !WireGuardImport.isValidKey(peer.publicKey) {
                return "wg.error.peer.publicKey".l10n(zh: "第 %1$@ 个 Peer 的公钥字段无效：%2$@", n, keyError)
            }
            if !peer.preSharedKey.isEmpty && !WireGuardImport.isValidKey(peer.preSharedKey) {
                return "wg.error.peer.presharedKey".l10n(zh: "第 %1$@ 个 Peer 的预共享密钥字段无效：%2$@", n, keyError)
            }
            for raw in peer.allowedIps where !WireGuardImport.isValidAddressOrCIDR(raw) {
                return "wg.error.peer.allowedIPs".l10n(zh: "第 %1$@ 个 Peer 的 AllowedIPs 字段无效：「%2$@」不是合法的 IP 或 CIDR", n, raw)
            }
            if !WireGuardImport.isValidHost(peer.server) {
                return "wg.error.peer.host".l10n(zh: "第 %@ 个 Peer 的服务器主机名字段无效：不能为空，也不能包含空格或逗号", n)
            }
            if !(1...65535).contains(peer.port) {
                return "wg.error.peer.port".l10n(zh: "第 %@ 个 Peer 的端口字段无效：必须在 1–65535 之间", n)
            }
        }
        if let claims = proxy.wgClaims {
            if let error = normalizeWireGuardClaims(claims).error { return error }
        }
        return nil
    }

    /// Validate a hand-edited WireGuard node before saving.
    static func validateWireGuardProxy(_ proxy: CustomProxy) -> String? {
        if let missing = proxy.missingRequiredField() {
            return "wg.error.incomplete".l10n(zh: "节点配置不完整：%@", missing)
        }
        if !NetworkRouting.validNodeName(proxy.name) {
            return "wg.error.nameChars".l10n(zh: "名称不能包含逗号或换行，请修改后重试")
        }
        if WireGuardInjection.isBuiltinOutboundName(proxy.name.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return "wg.error.nameBuiltin".l10n(zh: "名称「%@」是内建出站名，请换一个名字", proxy.name.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return wireGuardValidationError(proxy)
    }

    /// Save a WireGuard draft into this store (validated, renamed to
    /// avoid duplicates) and persist it. The caller then calls
    /// ProfileStore.prepareWireGuardNodes() to reach both cores.
    @discardableResult
    func addWireGuardDraft(_ draft: WireGuardImport.Draft,
                           name: String,
                           claims: [String]) throws -> CustomProxy {
        let proxy = try Self.wireGuardProxyForSaving(
            draft, name: name, claims: claims,
            existingNames: Self.existingLocalProxyNames(in: self))
        let previous = proxies
        if let index = proxies.firstIndex(where: { $0.id == proxy.id }) {
            proxies[index] = proxy
        } else {
            proxies.append(proxy)
        }
        do {
            try save()
        } catch {
            proxies = previous
            throw error
        }
        return proxy
    }

    /// Bake whatever is stored on disk right now (form proxies +
    /// raw definitions) into `text`. Every bake path must use this —
    /// a bake that only knew the form proxies would silently drop
    /// the raw definitions from the profile.
    ///
    /// WireGuard nodes are deliberately excluded: they reach the core
    /// through the apply-time compose patch (WireGuardInjection), so
    /// they never need to be written into a subscription file or the
    /// shared config copy. `bakeCurrentForValidation` includes them
    /// only for the temporary validation copy.
    static func bakeCurrent(into text: String) -> String {
        let store = CustomProxyStore()
        let proxies = store.proxies.filter { $0.type != "wireguard" }
        let raw = store.rawProxies.filter { definition in
            guard case .object(let dict) = definition else { return true }
            if case .string(let type)? = dict["type"] { return type != "wireguard" }
            return true
        }
        return bakeProxies(proxies, raw: raw, into: text)
    }

    /// Full local-overrides text used ONLY to validate a candidate
    /// config (written to a temp file, never to the profile/shared
    /// file): includes WireGuard nodes so rules that already point at
    /// them pass the core's validation before the patch is applied.
    static func bakeCurrentForValidation(into text: String) -> String {
        let store = CustomProxyStore()
        let allNames = wireGuardNodeNames(in: store)
        let analysis = WireGuardInjection.analyze(sourceText: text, requestedNames: allNames)
        let allowed = analysis.injectableNames
        let proxies = store.proxies.filter { proxy in
            guard proxy.type == "wireguard" else { return true }
            return validateWireGuardProxy(proxy) == nil && allowed.contains(proxy.name)
        }
        let raw = store.rawProxies.filter { definition in
            guard case .object(let dict) = definition,
                  dict["type"]?.stringValue == "wireguard",
                  let name = dict["name"]?.stringValue else { return true }
            return allowed.contains(name)
        }
        return bakeProxies(proxies, raw: raw, into: text)
    }

    /// Insert (or re-insert) the custom proxies into a profile's
    /// YAML text: any previously inserted block is removed first,
    /// then the current list is written right after the `proxies:`
    /// line. When the profile has no `proxies:` key, or the list is
    /// empty, the text is returned with any stale block removed.
    static func bakeProxies(_ proxies: [CustomProxy], raw rawProxies: [JSONValue] = [], into text: String) -> String {
        // The lines are compared whole, so a CRLF file would get a
        // second `proxies:` key.
        let text = proxies.isEmpty && rawProxies.isEmpty ? text : text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = text.components(separatedBy: "\n")
        // Remove a previously baked block, if any.
        if let begin = lines.firstIndex(of: beginMarker),
           let end = lines.firstIndex(of: endMarker), end >= begin {
            lines.removeSubrange(begin...end)
        }
        guard !proxies.isEmpty || !rawProxies.isEmpty else { return lines.joined(separator: "\n") }
        let proxiesIndex: Int
        if let existing = lines.firstIndex(where: { $0 == "proxies:" || $0.hasPrefix("proxies: ") }) {
            proxiesIndex = existing
        } else {
            // No `proxies:` key at all (MinimalConfig / proxy-providers-only
            // subscription): create the section so the nodes still land in
            // the validation text. Insert before proxy-groups when present,
            // else at the end of the document.
            var at = lines.firstIndex(where: {
                let t = $0.trimmingCharacters(in: .whitespaces)
                return t == "proxy-groups:" || t.hasPrefix("proxy-groups: ")
            }) ?? lines.count
            while at > 0 && lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
            lines.insert("proxies:", at: at)
            proxiesIndex = at
        }
        // v0.2.194: same inline-value trap as bakeSection — a
        // block inserted after `proxies: []` is invalid YAML
        // ("did not find expected key"). An empty inline value
        // carries no entries, so normalise the line to the bare
        // key first; a non-empty flow value is left alone (the
        // validation gate keeps refusing rather than silently
        // dropping the host's entries).
        if lines[proxiesIndex] != "proxies:" {
            let inlineValue = String(lines[proxiesIndex].dropFirst("proxies:".count))
                .trimmingCharacters(in: .whitespaces)
            if ["[]", "null", "~", ""].contains(inlineValue) {
                lines[proxiesIndex] = "proxies:"
            }
        }
        // v0.2.207: never bake a local node twice. A node that the
        // user already imported directly (so it sits literally in
        // the host profile's `proxies:` section) must not be baked
        // in again — a baked YAML with a duplicated `- name:` traps
        // the launch-time Dictionary(uniqueKeysWithValues:) in
        // ProxyStore (v0.2.206 crash loop, DIY import: 53 names
        // baked twice). Collect the host's literal proxy names and
        // drop any local node (form or raw) that already has one.
        var hostNames: Set<String> = []
        do {
            var i = proxiesIndex + 1
            while i < lines.count {
                let line = lines[i]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !line.hasPrefix(" ") && !line.hasPrefix("\t") && !isListItem(trimmed) {
                    break // next top-level key: end of proxies: section
                }
                if trimmed.hasPrefix("- name:") {
                    let name = Self.exactName(from: trimmed)
                    if !name.isEmpty { hostNames.insert(name) }
                }
                i += 1
            }
        }
        let proxies = proxies.filter { !hostNames.contains($0.name) }
        let rawProxies = rawProxies.filter { definition in
            guard case .object(let dict) = definition,
                  case .string(let name) = dict["name"] else { return true }
            return !hostNames.contains(name)
        }
        guard !proxies.isEmpty || !rawProxies.isEmpty else { return lines.joined(separator: "\n") }
        // v0.2.196: match the host's item indent (same trap as
        // bakeSection — a host whose `proxies:` items sit at 4
        // spaces breaks on 2-space inserts; see
        // CustomSubscriptionStore.sectionContentIndent). The user
        // has no custom proxies now, so this is hardening, not the
        // active line-87 bug.
        var contentLines: [String] = []
        for proxy in proxies { contentLines.append(contentsOf: proxy.yamlLines()) }
        for definition in rawProxies { contentLines.append(contentsOf: YAMLValue.proxyItemLines(for: definition, indent: 2)) }
        contentLines = reindent(contentLines, by: sectionContentIndent(in: lines, after: proxiesIndex) - 2)
        var block: [String] = [beginMarker]
        block.append(contentsOf: contentLines)
        block.append(endMarker)
        lines.insert(contentsOf: block, at: proxiesIndex + 1)
        // A local node only exists in `proxies:` — the profile's own
        // groups are what the Proxies page renders. Add every baked
        // local node to the profile's select groups (creating a
        // fallback group when it has none) so a WireGuard/custom
        // node is actually selectable; without this it is invisible
        // in every rule-mode group.
        let bakedNames = proxies.map(\.name) + rawProxies.compactMap { definition -> String? in
            guard case .object(let dict) = definition,
                  case .string(let name) = dict["name"], !name.isEmpty else { return nil }
            return name
        }
        _ = ensureCustomProxyMembership(bakedNames, in: &lines)
        return lines.joined(separator: "\n")
    }

    /// Add local proxy names to every non-hidden `select` group in
    /// `proxy-groups:` (idempotent). Handles both block member lists
    /// and single-line flow lists (`proxies: [a, b]`). If the
    /// profile has no select group, creates a `自定义代理` select
    /// group at the end of the section so the new node is still
    /// visible in the Proxies page.
    static func ensureCustomProxyMembership(_ names: [String], in lines: inout [String]) -> Bool {
        var uniqueNames: [String] = []
        for name in names where !name.isEmpty && !uniqueNames.contains(name) {
            uniqueNames.append(name)
        }
        guard !uniqueNames.isEmpty else { return false }
        func indentWidth(_ line: String) -> Int {
            line.prefix(while: { $0 == " " || $0 == "\t" }).count
        }
        func unquote(_ raw: String) -> String {
            var value = raw.trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
                value = value.replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            }
            return value
        }
        func pair(_ text: String) -> (key: String, value: String)? {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { return nil }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : (key, value)
        }
        func parseFlow(_ value: String) -> [String] {
            guard value.hasPrefix("["), value.hasSuffix("]") else { return [] }
            let inner = String(value.dropFirst().dropLast())
            var out: [String] = []
            var current = ""
            var quote: Character?
            var escaped = false
            for ch in inner {
                if escaped { current.append(ch); escaped = false; continue }
                if ch == "\\" && quote != nil { escaped = true; current.append(ch); continue }
                if let q = quote {
                    current.append(ch)
                    if ch == q { quote = nil }
                    continue
                }
                if ch == "\"" || ch == "'" { quote = ch; current.append(ch); continue }
                if ch == "," {
                    let item = unquote(current)
                    if !item.isEmpty { out.append(item) }
                    current = ""
                    continue
                }
                current.append(ch)
            }
            let last = unquote(current)
            if !last.isEmpty { out.append(last) }
            return out
        }
        func existingFlowItems(_ value: String) -> [String] {
            parseFlow(value)
        }
        func addGroupHeader(at index: Int, listIndent: Int, sectionEnd: inout Int) {
            let pad = String(repeating: " ", count: listIndent)
            let keyIndent = String(repeating: " ", count: listIndent + 2)
            let itemIndent = String(repeating: " ", count: listIndent + 4)
            var block = ["\(pad)- name: 自定义代理", "\(keyIndent)type: select", "\(keyIndent)proxies:"]
            for name in uniqueNames { block.append("\(itemIndent)- \(CustomProxy.quote(name))") }
            block.append("\(itemIndent)- DIRECT")
            lines.insert(contentsOf: block, at: index)
            sectionEnd += block.count
        }

        guard let groupStart = lines.firstIndex(where: {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return t == "proxy-groups:" || t.hasPrefix("proxy-groups: ")
        }) else {
            if let last = lines.last, !last.isEmpty { lines.append("") }
            lines.append("proxy-groups:")
            let pad = "  "
            let keyPad = "    "
            let itemPad = "      "
            lines.append("\(pad)- name: 自定义代理")
            lines.append("\(keyPad)type: select")
            lines.append("\(keyPad)proxies:")
            for name in uniqueNames { lines.append("\(itemPad)- \(CustomProxy.quote(name))") }
            lines.append("\(itemPad)- DIRECT")
            return true
        }
        // Empty inline section `proxy-groups: []` -> block form.
        let headerValue = String(lines[groupStart].dropFirst("proxy-groups:".count))
            .trimmingCharacters(in: .whitespaces)
        if !headerValue.isEmpty {
            if ["[]", "null", "~"].contains(headerValue) {
                lines[groupStart] = "proxy-groups:"
            } else {
                // Non-empty flow mapping is unusual; leave untouched.
                return false
            }
        }
        var sectionEnd = lines.count
        for i in (groupStart + 1)..<lines.count {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty && !t.hasPrefix("#") && indentWidth(line) == 0 && !isListItem(t) {
                sectionEnd = i
                break
            }
        }
        var listIndent = Int.max
        for i in (groupStart + 1)..<sectionEnd {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("- ") || t == "-" {
                listIndent = min(listIndent, indentWidth(line))
            }
        }
        if listIndent == Int.max {
            var end = sectionEnd
            addGroupHeader(at: groupStart + 1, listIndent: 2, sectionEnd: &end)
            return true
        }
        var starts: [Int] = []
        for i in (groupStart + 1)..<sectionEnd {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if indentWidth(line) == listIndent && (t.hasPrefix("- ") || t == "-") {
                starts.append(i)
            }
        }
        var changed = false
        var sawSelect = false
        // Process bottom-up so insertions keep earlier indices valid.
        for (idx, start) in starts.enumerated().reversed() {
            let end = idx + 1 < starts.count ? starts[idx + 1] : sectionEnd
            var groupName = ""
            var groupType = ""
            var hidden = false
            for i in start..<end {
                var text = lines[i].trimmingCharacters(in: .whitespaces)
                if i == start {
                    if text == "-" { continue }
                    guard text.hasPrefix("- ") else { continue }
                    text = String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                }
                guard let kv = pair(text) else { continue }
                switch kv.key {
                case "name": groupName = unquote(kv.value)
                case "type": groupType = unquote(kv.value).lowercased()
                case "hidden": hidden = ["true", "yes", "1", "on"].contains(unquote(kv.value).lowercased())
                default: break
                }
            }
            guard !groupType.isEmpty else { continue }
            guard groupType == "select" || groupType == "selector" else { continue }
            guard !hidden else { continue }
            sawSelect = true
            _ = groupName
            // Locate the group's explicit proxies: key.
            var proxiesLine: Int?
            var proxiesIndent = 0
            for i in start..<end {
                var text = lines[i].trimmingCharacters(in: .whitespaces)
                if i == start {
                    guard text.hasPrefix("- ") else { continue }
                    text = String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                }
                guard let kv = pair(text), kv.key == "proxies" else { continue }
                proxiesLine = i
                proxiesIndent = lines[i].prefix(while: { " \t-".contains($0) }).count
                break
            }
            if let pLine = proxiesLine, let kv = pair({
                var text = lines[pLine].trimmingCharacters(in: .whitespaces)
                if pLine == start, text.hasPrefix("- ") { text = String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
                return text
            }()) {
                let value = kv.value
                if value.hasPrefix("[") && value.hasSuffix("]") {
                    let existing = existingFlowItems(value)
                    let missing = uniqueNames.filter { !existing.contains($0) }
                    if !missing.isEmpty {
                        let merged = existing + missing
                        // Keeps the "- " when this is the group's first key.
                        let pad = lines[pLine].prefix(proxiesIndent)
                        lines[pLine] = "\(pad)proxies: [\(merged.map { CustomProxy.quote($0) }.joined(separator: ", "))]"
                        changed = true
                    }
                } else if value.isEmpty {
                    var memberIndent = proxiesIndent + 2
                    var existing: [String] = []
                    var insertAt = pLine + 1
                    var j = pLine + 1
                    while j < end {
                        let line = lines[j]
                        let t = line.trimmingCharacters(in: .whitespaces)
                        if t.isEmpty || t.hasPrefix("#") { j += 1; continue }
                        // The members may line up with `proxies:`.
                        if indentWidth(line) < proxiesIndent || (indentWidth(line) == proxiesIndent && !isListItem(t)) { break }
                        if isListItem(t) {
                            memberIndent = indentWidth(line)
                            let item = t == "-" ? "" : unquote(String(t.dropFirst(2)))
                            if !item.isEmpty { existing.append(item) }
                            insertAt = j + 1
                        }
                        j += 1
                    }
                    let missing = uniqueNames.filter { !existing.contains($0) }
                    if !missing.isEmpty {
                        let pad = String(repeating: " ", count: memberIndent)
                        let ins = missing.map { "\(pad)- \(CustomProxy.quote($0))" }
                        lines.insert(contentsOf: ins, at: insertAt)
                        let delta = ins.count
                        // Adjust outstanding section/start indices (we only
                        // insert after pLine inside this bottom-up pass).
                        _ = delta
                        changed = true
                        // Earlier groups lie above `insertAt`, so their
                        // indices are unaffected.
                    }
                }
            } else {
                // Select group has no explicit proxies list (e.g. use: only).
                var keyIndent = listIndent + 2
                for i in (start + 1)..<end {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("type:") || t.hasPrefix("name:") {
                        keyIndent = indentWidth(lines[i]); break
                    }
                }
                let keyPad = String(repeating: " ", count: keyIndent)
                let itemPad = String(repeating: " ", count: keyIndent + 2)
                var ins = ["\(keyPad)proxies:"]
                for name in uniqueNames { ins.append("\(itemPad)- \(CustomProxy.quote(name))") }
                lines.insert(contentsOf: ins, at: end)
                changed = true
            }
        }
        if !sawSelect {
            var end = sectionEnd
            addGroupHeader(at: end, listIndent: listIndent, sectionEnd: &end)
            changed = true
        }
        return changed
    }

    /// Leading-space count of the first content line of the section
    /// starting after `keyIndex` (v0.2.196; same rule as
    /// CustomSubscriptionStore.sectionContentIndent): the host's
    /// item indent, 0 when the list starts at column 0. Empty and
    /// comment lines are skipped; any other non-indented line means
    /// the section is empty and the default 2 is returned.
    private static func sectionContentIndent(in lines: [String], after keyIndex: Int) -> Int {
        for idx in (keyIndex + 1)..<lines.endIndex {
            let line = lines[idx]
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                var count = 0
                for ch in line {
                    if ch == " " || ch == "\t" { count += 1 } else { break }
                }
                return count
            }
            return isListItem(line) ? 0 : 2
        }
        return 2
    }

    private static func isListItem(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("- ") || trimmed == "-"
    }

    /// Re-indent generated block lines by `shift` extra (or fewer) spaces
    /// (v0.2.196; same rule as
    /// CustomSubscriptionStore.reindent): every proxy generator
    /// uses 2 as the base indent. Empty and comment lines are
    /// left alone; the begin/end marker comments are never passed
    /// through here.
    private static func reindent(_ lines: [String], by shift: Int) -> [String] {
        guard shift != 0 else { return lines }
        let pad = String(repeating: " ", count: max(0, shift))
        return lines.map { line in
            line.isEmpty || line.hasPrefix("#") ? line : pad + line.dropFirst(max(0, -shift))
        }
    }

    /// The group/proxy name on a `- name: ...` line, quotes
    /// stripped (same rule as CustomSubscriptionStore.exactName):
    /// "US" parses to US, `"US"` and `'US'` too.
    private static func exactName(from line: String, key: String = "- name:") -> String {
        guard let range = line.range(of: key) else { return "" }
        var value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if (value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2) ||
            (value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2) {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }

    /// Apply stored filter overrides to a profile's YAML text: for
    /// each overridden group, the `filter:` line inside that group's
    /// block is replaced (or inserted after the group's `name:` line
    /// when it has none). The replacement is scoped to the group
    /// block (from its `- name:` line to the next list item or the
    /// end of the `proxy-groups:` section).
    static func bakeFilterOverrides(_ overrides: [String: String], into text: String) -> String {
        guard !overrides.isEmpty else { return text }
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for (group, filter) in overrides {
            // Exact-name match: a filter for "US" must not land on
            // the first "- name: US-2" (the old contains() match did
            // exactly that — audit B20). The name is parsed out of
            // the `- name:` line (quotes stripped) and compared
            // exactly; a flow-style `- {name: US}` line has no
            // `- name:` prefix and is skipped, like before.
            guard let nameIndex = lines.firstIndex(where: {
                let trimmed = $0.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix("- name:") && Self.exactName(from: trimmed) == group
            }) else { continue }
            var end = lines.count
            for i in (nameIndex + 1)..<lines.count {
                let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("- name:") || (!trimmed.hasPrefix(" ") && !trimmed.isEmpty && !lines[i].hasPrefix(" ")) {
                    end = i
                    break
                }
            }
            // The group's keys start where `name` does.
            let pad = lines[nameIndex].prefix(while: { $0 == " " || $0 == "\t" }) + "  "
            if let filterIndex = (nameIndex..<end).first(where: {
                lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("filter:")
            }) {
                lines[filterIndex] = "\(pad)filter: \(CustomProxy.quote(filter))"
            } else {
                lines.insert("\(pad)filter: \(CustomProxy.quote(filter))", at: nameIndex + 1)
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - WireGuard import (.conf file / pasted wg-quick config)

/// Parses standard WireGuard `wg-quick` `.conf` text (also the text
/// encoded in the WireGuard app's QR code) into a `CustomProxy` of
/// type `wireguard`. The first `[Peer]` maps to the form's regular
/// fields; extra peers are kept in `wgExtraPeers` and emitted as the
/// core's `peers:` array. Like OpenVPN import, parsing produces
/// warnings instead of silently dropping directives the app cannot
/// represent, and the caller always opens the prefilled form before
/// saving (no silent save).
enum WireGuardImport {
    struct Result {
        var proxy: CustomProxy
        var warnings: [String]
        /// Every peer's AllowedIPs (normalized to CIDR), for the
        /// generated profile's rules.
        var allowedIPs: [String]
    }

    /// Confirmation draft produced by parsing a `.conf` / link. The
    /// caller asks the user for a name (and optionally edits the
    /// suggested claims), then saves it through CustomProxyStore.
    /// `description` / `debugDescription` deliberately summarize only
    /// non-secret facts — never the private or pre-shared key.
    struct Draft: Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
        var id: String { proxy.id }
        /// Suggested name from the file/link; may be empty (the
        /// confirmation UI then asks the user to fill one in).
        var suggestedName: String
        /// endpoint host:port (IPv6 bracketed).
        var server: String
        /// Interface Address values (CIDR, prefix preserved).
        var localAddresses: [String]
        var dns: [String]
        var peerCount: Int
        /// True when the AllowedIPs ask for the whole default route
        /// (both 0.0.0.0/0 and ::/0, or no AllowedIPs at all).
        var requiresFullTunnel: Bool
        /// Suggested internal claims (see suggestedClaims(for:)).
        var suggestedClaims: [String]
        /// Parser notes (never contain key material).
        var warnings: [String]
        /// The parsed node ready to save.
        var proxy: CustomProxy

        var description: String {
            var parts = ["WireGuard 草稿"]
            if !suggestedName.isEmpty { parts.append("名称：\(suggestedName)") }
            parts.append("服务器：\(server)")
            if !localAddresses.isEmpty { parts.append("本机地址：\(localAddresses.joined(separator: ", "))") }
            if !dns.isEmpty { parts.append("DNS：\(dns.joined(separator: ", "))") }
            parts.append("Peer：\(peerCount)")
            parts.append(requiresFullTunnel ? "接管全部流量" : "仅接管指定网段")
            if !suggestedClaims.isEmpty { parts.append("建议网段：\(suggestedClaims.joined(separator: ", "))") }
            if !warnings.isEmpty { parts.append("提示：\(warnings.joined(separator: "；"))") }
            return parts.joined(separator: "；")
        }

        var debugDescription: String { description }
    }

    enum ImportError: Error, LocalizedError {
        case emptyFile
        case notUTF8
        case fileTooLarge
        case downloadCancelled
        case notWireGuardText
        case missingInterface
        case missingPrivateKey
        case missingAddress
        case noPeer
        case missingPeerPublicKey(Int)
        case missingEndpoint(Int)
        case invalidEndpoint(Int, String)
        case invalidLink
        case downloadFailed(String)

        var errorDescription: String? {
            switch self {
            case .emptyFile:
                return "wg.import.empty".l10n(zh: "文件为空")
            case .notUTF8:
                return "wg.import.notUTF8".l10n(zh: "不是 UTF-8 文本，请另存为 UTF-8 后再导入")
            case .fileTooLarge:
                return "wg.import.tooLarge".l10n(zh: "文件超过 1 MB 限制，无法导入")
            case .downloadCancelled:
                return "wg.import.cancelled".l10n(zh: "已取消下载")
            case .notWireGuardText:
                return "wg.import.notConfig".l10n(zh: "不是有效的 WireGuard 配置（需要 [Interface] 和 [Peer]）")
            case .missingInterface:
                return "wg.import.noInterface".l10n(zh: "缺少 [Interface] 段")
            case .missingPrivateKey:
                return "wg.import.noPrivateKey".l10n(zh: "[Interface] 缺少 PrivateKey（私钥）")
            case .missingAddress:
                return "wg.import.noAddress".l10n(zh: "[Interface] 缺少有效的 Address（IP 地址）")
            case .noPeer:
                return "wg.import.noPeer".l10n(zh: "缺少 [Peer] 段")
            case .missingPeerPublicKey(let index):
                return "wg.import.noPeerKey".l10n(zh: "第 %@ 个 [Peer] 缺少 PublicKey（服务器公钥）", index)
            case .missingEndpoint(let index):
                return "wg.import.noEndpoint".l10n(zh: "第 %@ 个 [Peer] 缺少 Endpoint（服务器地址和端口）", index)
            case .invalidEndpoint(let index, let value):
                return "wg.import.badEndpoint".l10n(zh: "第 %1$@ 个 [Peer] 的 Endpoint「%2$@」无效（需要 host:port，IPv6 需写成 [addr]:port）", index, value)
            case .invalidLink:
                return "wg.import.badLink".l10n(zh: "链接无效：支持粘贴 WireGuard 配置文本、https://… .conf 直链，或 wireguard:// / wg:// 后的 base64 配置")
            case .downloadFailed(let detail):
                return "wg.import.downloadFailed".l10n(zh: "下载失败：%@", detail)
            }
        }
    }

    static let maxConfigBytes = 1024 * 1024
    static let downloadTimeout: TimeInterval = 10

    /// Replaces characters that would break rule lines (comma, CR/LF)
    /// with a safe underscore, used only for import-derived names.
    static func sanitizedNodeName(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .map { ch -> Character in
                if ch == "," || ch == "，" || ch == "\n" || ch == "\r" || ch == "\t" { return "_" }
                return ch
            }
        let text = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "WireGuard" : text
    }

    /// Installed by the app: asks the user before any external download,
    /// showing the host in the prompt. Tests can install their own stub.
    @MainActor static var downloadConfirmationHandler: ((URL) async -> Bool)?

    /// URL that would be downloaded for this link, if any (for the prompt
    /// and for tests). Inline `wireguard://<base64>` links return nil.
    static func downloadURL(for rawLink: String) -> URL? {
        let link = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = link.lowercased()
        if lower.hasPrefix("wireguard://") || lower.hasPrefix("wg://") {
            let prefix = lower.hasPrefix("wireguard://") ? "wireguard://" : "wg://"
            let rest = String(link.dropFirst(prefix.count))
            if lower.hasPrefix("wireguard://http") || lower.hasPrefix("wg://http") {
                return URL(string: rest)
            }
            return nil
        }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            return URL(string: link)
        }
        return nil
    }

    /// Decodes .conf bytes for every import path (file picker, external
    /// open, download link): empty/whitespace is `emptyFile`; UTF-8 (with
    /// optional BOM) and UTF-16 with a BOM decode; any other encoding is
    /// `notUTF8` instead of being misreported as an empty file.
    static func decodeConfigData(_ data: Data) throws -> String {
        if data.isEmpty { throw ImportError.emptyFile }
        let bytes = [UInt8](data.prefix(4))
        let text: String
        if bytes.starts(with: [0xFF, 0xFE, 0x00, 0x00]) || bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            throw ImportError.notUTF8
        } else if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            guard let decoded = String(data: data, encoding: .utf16) else { throw ImportError.notUTF8 }
            text = decoded
        } else if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            guard let decoded = String(data: data.dropFirst(3), encoding: .utf8) else { throw ImportError.notUTF8 }
            text = decoded
        } else {
            guard let decoded = String(data: data, encoding: .utf8) else { throw ImportError.notUTF8 }
            text = decoded
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ImportError.emptyFile
        }
        return text
    }

    /// Reads a security-scoped .conf file with a hard 1 MB limit before
    /// decoding, so a huge file never enters memory in full.
    static func readConfigFile(at url: URL) throws -> String {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize, size > maxConfigBytes {
            throw ImportError.fileTooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxConfigBytes + 1) ?? Data()
        guard data.count <= maxConfigBytes else { throw ImportError.fileTooLarge }
        return try decodeConfigData(data)
    }

    /// Does this text look like a WireGuard config? Used by the
    /// unified importer/QR scanner to route `.conf` input here instead
    /// of treating it as an unknown subscription line.
    static func looksLikeConfig(_ text: String) -> Bool {
        let lines = text.components(separatedBy: .newlines)
        var hasInterface = false
        var hasKeyOrPeer = false
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if line == "[interface]" || line.hasPrefix("[interface] ") { hasInterface = true }
            if line == "[peer]" || line.hasPrefix("[peer] ") { hasKeyOrPeer = true }
            if line.hasPrefix("privatekey") && hasInterface { hasKeyOrPeer = true }
        }
        return hasInterface && hasKeyOrPeer
    }

    /// Import from pasted text, an https/http `.conf` URL, or a
    /// `wireguard://` / `wg://` URI carrying base64 / percent-encoded
    /// config text.
    static func importLink(_ rawLink: String, suggestedName: String = "") async throws -> Result {
        let link = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !link.isEmpty else { throw ImportError.emptyFile }
        if looksLikeConfig(link) {
            return try await parseConfigOffMain(link, suggestedName: suggestedName)
        }
        let lower = link.lowercased()
        if lower.hasPrefix("wireguard://") || lower.hasPrefix("wg://") {
            let prefix = lower.hasPrefix("wireguard://") ? "wireguard://" : "wg://"
            let rest = String(link.dropFirst(prefix.count))
            if let data = decodeBase64Flexible(rest),
               let text = String(data: data, encoding: .utf8),
               looksLikeConfig(text) {
                return try parseConfig(text, suggestedName: suggestedName)
            }
            if let decoded = rest.removingPercentEncoding, looksLikeConfig(decoded) {
                return try parseConfig(decoded, suggestedName: suggestedName)
            }
            if lower.hasPrefix("wireguard://http") || lower.hasPrefix("wg://http") {
                let inner = String(rest)
                if let url = URL(string: inner) {
                    let downloaded = try await downloadConfig(from: url)
                    return try parseConfig(downloaded, suggestedName: suggestedName.isEmpty ? url.deletingPathExtension().lastPathComponent : suggestedName)
                }
            }
            throw ImportError.invalidLink
        }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            guard let url = URL(string: link) else { throw ImportError.invalidLink }
            let text = try await downloadConfig(from: url)
            return try parseConfig(text, suggestedName: suggestedName.isEmpty ? url.deletingPathExtension().lastPathComponent : suggestedName)
        }
        throw ImportError.invalidLink
    }

    private static func downloadConfig(from url: URL) async throws -> String {
        let approved: Bool
        if let handler = await MainActor.run(body: { downloadConfirmationHandler }) {
            approved = await handler(url)
        } else {
            approved = false
        }
        guard approved else { throw ImportError.downloadCancelled }
        var request = URLRequest(url: url)
        request.timeoutInterval = downloadTimeout
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let response: URLResponse
        var data = Data()
        do {
            let (bytes, rawResponse) = try await URLSession.shared.bytes(for: request)
            response = rawResponse
            guard let http = rawResponse as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                if let http = rawResponse as? HTTPURLResponse {
                    throw ImportError.downloadFailed("wg.import.http".l10n(zh: "服务器返回状态码 %@", http.statusCode))
                }
                throw ImportError.downloadFailed("wg.import.badResponse".l10n(zh: "服务器返回异常状态"))
            }
            if http.expectedContentLength > Int64(maxConfigBytes) {
                throw ImportError.fileTooLarge
            }
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxConfigBytes { throw ImportError.fileTooLarge }
            }
        } catch let error as ImportError {
            throw error
        } catch {
            throw ImportError.downloadFailed(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw ImportError.downloadFailed("wg.import.badResponse".l10n(zh: "服务器返回异常状态"))
        }
        guard !data.isEmpty else {
            throw ImportError.downloadFailed("wg.import.emptyResponse".l10n(zh: "服务器返回了空内容"))
        }
        if let contentType = http.value(forHTTPHeaderField: "Content-Type"),
           contentType.lowercased().contains("text/html") {
            throw ImportError.downloadFailed("wg.import.html".l10n(zh: "服务器返回的是网页，不是 .conf 文件"))
        }
        let text = try decodeConfigData(data)
        guard looksLikeConfig(text) else { throw ImportError.notWireGuardText }
        return text
    }

    private static func decodeBase64Flexible(_ text: String) -> Data? {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        cleaned = cleaned.filter { !$0.isWhitespace }
        guard !cleaned.isEmpty else { return nil }
        let remainder = cleaned.count % 4
        if remainder == 1 { return nil }
        if remainder != 0 { cleaned += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: cleaned)
    }

    /// Interface keys wg-quick lets a config repeat: every line counts.
    private static let listKeys: Set<String> = ["address", "dns"]

    /// Parse `wg-quick` config text into a prefilled WireGuard proxy.
    static func parseConfig(_ text: String, suggestedName: String = "") throws -> Result {
        if text.utf8.count > maxConfigBytes { throw ImportError.fileTooLarge }
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportError.emptyFile
        }
        guard looksLikeConfig(cleaned) else { throw ImportError.notWireGuardText }

        var warnings: [String] = []
        var interface: [String: String] = [:]
        var peers: [[String: String]] = []
        var currentPeer: [String: String]?
        var currentAllowed: [String] = []
        var section = ""

        func finishPeer() {
            guard var peer = currentPeer else { return }
            peer["allowedips"] = currentAllowed.joined(separator: ",")
            peers.append(peer)
            currentPeer = nil
            currentAllowed = []
        }
        var interfaceSeen = false

        func normalizedKey(_ raw: String) -> String {
            raw.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        func stripInlineComment(_ line: String) -> String {
            var out = ""
            var previousWasSpace = true
            for ch in line {
                if (ch == "#" || ch == ";") && previousWasSpace { break }
                out.append(ch)
                previousWasSpace = ch == " " || ch == "\t"
            }
            return out.trimmingCharacters(in: .whitespaces)
        }

        for rawLine in cleaned.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            let line = stripInlineComment(trimmed)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                let name = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces).lowercased()
                if name == "interface" {
                    section = "interface"
                    interfaceSeen = true
                } else if name == "peer" {
                    section = "peer"
                    finishPeer()
                    currentPeer = [:]
                } else {
                    section = ""
                    warnings.append("wg.warn.section".l10n(zh: "已忽略不支持的段 [%@]", name))
                    finishPeer()
                }
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = normalizedKey(String(line[..<eq]))
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            switch section {
            case "interface":
                if let earlier = interface[key], Self.listKeys.contains(key) {
                    interface[key] = earlier.isEmpty ? value : earlier + "," + value
                    continue
                }
                if interface[key] != nil {
                    warnings.append("wg.warn.ifaceDup".l10n(zh: "Interface 的 %@ 重复出现，使用最后一个值", key))
                }
                interface[key] = value
            case "peer":
                if key == "allowedips" {
                    // Joined once below: a config may carry thousands of lines.
                    currentAllowed.append(value)
                    continue
                }
                if currentPeer?[key] != nil {
                    warnings.append("wg.warn.peerDup".l10n(zh: "Peer 的 %@ 重复出现，使用最后一个值", key))
                }
                currentPeer?[key] = value
            default:
                warnings.append("wg.warn.orphan".l10n(zh: "已忽略不属于任何段的选项 %@", key))
            }
        }
        finishPeer()

        guard interfaceSeen else { throw ImportError.missingInterface }
        guard let privateKey = interface["privatekey"]?.trimmingCharacters(in: .whitespaces), !privateKey.isEmpty else {
            throw ImportError.missingPrivateKey
        }
        let normalizedPrivateKey = WireGuardInjection.normalizedKey(privateKey)
        if normalizedPrivateKey == nil {
            warnings.append("wg.warn.privateKey".l10n(zh: "PrivateKey 不是有效的 32 字节 Base64 密钥，保存/连接可能失败"))
        }
        let privateKeyValue = normalizedPrivateKey ?? privateKey

        // Address: first IPv4 and first IPv6 are used (core model has one each).
        var ipv4 = ""
        var ipv6 = ""
        var addressCount = 0
        for item in splitComma(interface["address"] ?? "") {
            guard let parsed = parseCIDR(item) else {
                warnings.append("wg.warn.address".l10n(zh: "Address「%@」不是有效的 IP/CIDR，已忽略", item))
                continue
            }
            addressCount += 1
            if parsed.family == 4 {
                if ipv4.isEmpty { ipv4 = parsed.cidr }
                else { warnings.append("wg.warn.extraV4".l10n(zh: "Address 中多余的 IPv4「%@」已忽略（核心只支持一个 IPv4 地址）", item)) }
            } else {
                if ipv6.isEmpty { ipv6 = parsed.cidr }
                else { warnings.append("wg.warn.extraV6".l10n(zh: "Address 中多余的 IPv6「%@」已忽略（核心只支持一个 IPv6 地址）", item)) }
            }
        }
        guard addressCount > 0 else { throw ImportError.missingAddress }

        var dnsServers: [String] = []
        for item in splitComma(interface["dns"] ?? "") {
            if isSupportedDNS(item) {
                if !dnsServers.contains(item) { dnsServers.append(item) }
            } else {
                warnings.append("wg.warn.dns".l10n(zh: "DNS「%@」不是单个 IP 服务器（或搜索域），已忽略", item))
            }
        }

        var mtu: Int?
        if let raw = interface["mtu"], !raw.isEmpty {
            if let value = Int(raw), value > 0 {
                if value < 1280 || value > 65495 {
                    warnings.append("wg.warn.mtuRange".l10n(zh: "MTU %@ 超出核心范围 1280–65495，连接时会被自动限制", value))
                }
                mtu = value
            } else {
                warnings.append("wg.warn.mtu".l10n(zh: "MTU「%@」无效，已忽略", raw))
            }
        }

        let ignoredInterfaceNames: [String: String] = [
            "listenport": "ListenPort", "fwmark": "FwMark", "table": "Table",
            "saveconfig": "SaveConfig", "preup": "PreUp", "postup": "PostUp",
            "predown": "PreDown", "postdown": "PostDown",
        ]
        for (key, display) in ignoredInterfaceNames.sorted(by: { $0.value < $1.value }) {
            if let value = interface[key], !value.isEmpty {
                warnings.append("wg.warn.ifaceNoEffect".l10n(zh: "Interface 的 %@ 在当前应用内不生效，已忽略", display))
            }
        }
        for key in interface.keys.sorted() where isAmneziaKey(key) {
            warnings.append("wg.warn.amnezia".l10n(zh: "AmneziaWG 选项 %@ 暂不支持，已忽略", key))
        }
        let knownInterface: Set<String> = [
            "privatekey", "address", "dns", "mtu", "listenport", "fwmark", "table",
            "saveconfig", "preup", "postup", "predown", "postdown",
        ]
        for key in interface.keys.sorted() where !knownInterface.contains(key) && !isAmneziaKey(key) {
            warnings.append("wg.warn.ifaceOption".l10n(zh: "已忽略不支持的 Interface 选项 %@", key))
        }

        guard !peers.isEmpty else { throw ImportError.noPeer }

        struct ParsedPeer {
            var server: String
            var port: Int
            var publicKey: String
            var preSharedKey: String
            var allowedIps: [String]
            var keepalive: Int?
        }
        var parsedPeers: [ParsedPeer] = []
        for (offset, peer) in peers.enumerated() {
            let index = offset + 1
            guard let rawPublicKey = peer["publickey"]?.trimmingCharacters(in: .whitespaces), !rawPublicKey.isEmpty else {
                throw ImportError.missingPeerPublicKey(index)
            }
            let normalizedPublicKey = WireGuardInjection.normalizedKey(rawPublicKey)
            if normalizedPublicKey == nil {
                warnings.append("wg.warn.peerKey".l10n(zh: "第 %@ 个 Peer 的 PublicKey 不是有效的 32 字节 Base64 密钥，保存/连接可能失败", index))
            }
            let publicKey = normalizedPublicKey ?? rawPublicKey
            guard let endpoint = peer["endpoint"]?.trimmingCharacters(in: .whitespaces), !endpoint.isEmpty else {
                throw ImportError.missingEndpoint(index)
            }
            let (host, port) = try parseEndpoint(endpoint, index: index)
            let rawPreSharedKey = peer["presharedkey"]?.trimmingCharacters(in: .whitespaces) ?? ""
            let preSharedKey: String
            if rawPreSharedKey.isEmpty {
                preSharedKey = ""
            } else {
                let normalized = WireGuardInjection.normalizedKey(rawPreSharedKey)
                if normalized == nil {
                    warnings.append(String(format: "wg.import.warn.presharedKey".l10n, "\(index)"))
                }
                preSharedKey = normalized ?? rawPreSharedKey
            }
            var allowed: [String] = []
            var allowedSeen = Set<String>()
            var itemIndex = 0
            for item in splitComma(peer["allowedips"] ?? "") {
                itemIndex += 1
                if itemIndex % 256 == 0 { try Task.checkCancellation() }
                guard let parsed = parseCIDR(item) else {
                    warnings.append("wg.warn.peerAllowed".l10n(zh: "第 %1$@ 个 Peer 的 AllowedIPs「%2$@」不是有效的 IP/CIDR，已忽略", index, item))
                    continue
                }
                if allowedSeen.insert(parsed.cidr).inserted { allowed.append(parsed.cidr) }
            }
            if allowed.isEmpty, peers.count > 1 {
                warnings.append("wg.warn.peerUnused".l10n(zh: "第 %@ 个 Peer 没有 AllowedIPs，流量不会走它", index))
            } else if allowed.isEmpty {
                warnings.append("wg.warn.peerNoAllowed".l10n(zh: "第 %@ 个 Peer 没有 AllowedIPs（核心将默认使用与本地地址同族的全部网段）", index))
            }
            var keepalive: Int?
            if let raw = peer["persistentkeepalive"], !raw.isEmpty {
                if let value = Int(raw), (0...65535).contains(value) {
                    keepalive = value
                } else {
                    warnings.append("wg.warn.keepalive".l10n(zh: "第 %1$@ 个 Peer 的 PersistentKeepalive「%2$@」无效，已忽略", index, raw))
                }
            }
            for key in peer.keys.sorted() {
                let known: Set<String> = ["publickey", "presharedkey", "endpoint", "allowedips", "persistentkeepalive"]
                if !known.contains(key) {
                    warnings.append("wg.warn.peerOption".l10n(zh: "第 %1$@ 个 Peer 的 %2$@ 选项已忽略", index, key))
                }
            }
            parsedPeers.append(ParsedPeer(server: host, port: port, publicKey: publicKey,
                                          preSharedKey: preSharedKey, allowedIps: allowed,
                                          keepalive: keepalive))
        }

        let keepaliveValues = Set(parsedPeers.compactMap { $0.keepalive }.filter { $0 != 0 })
        if keepaliveValues.count > 1 {
            warnings.append("wg.warn.keepaliveMixed".l10n(zh: "不同 Peer 的 PersistentKeepalive 不一致，使用第一个值"))
        }
        // The core has one value for all peers: an explicit 0 on one peer must
        // not switch off the keepalive another peer asks for.
        let keepalive = keepaliveValues.isEmpty
            ? parsedPeers.compactMap { $0.keepalive }.first
            : parsedPeers.compactMap { $0.keepalive }.first { $0 != 0 }
        let first = parsedPeers[0]

        var proxy = CustomProxy()
        let cleanName = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        proxy.name = WireGuardImport.sanitizedNodeName(cleanName.isEmpty ? first.server : cleanName)
        proxy.type = "wireguard"
        proxy.server = first.server
        proxy.port = first.port
        proxy.udp = true
        proxy.wgPrivateKey = privateKeyValue
        proxy.wgPublicKey = first.publicKey
        proxy.wgPreSharedKey = first.preSharedKey
        proxy.wgAllowedIps = first.allowedIps
        proxy.wgIp = ipv4
        proxy.wgIpv6 = ipv6
        proxy.wgMtu = mtu
        proxy.wgDns = dnsServers
        proxy.wgRemoteDnsResolve = !dnsServers.isEmpty
        proxy.wgPersistentKeepalive = keepalive
        if parsedPeers.count > 1 {
            proxy.wgExtraPeers = parsedPeers.dropFirst().map {
                WGPear(server: $0.server, port: $0.port, publicKey: $0.publicKey,
                       preSharedKey: $0.preSharedKey, allowedIps: $0.allowedIps)
            }
            warnings.append("wg.warn.multiPeer".l10n(zh: "包含 %@ 个 Peer：表单只编辑第一个，其余 Peer 原样保留", parsedPeers.count))
        }
        var allAllowed: [String] = []
        var allAllowedSeen = Set<String>()
        for peer in parsedPeers {
            for ip in peer.allowedIps where allAllowedSeen.insert(ip).inserted {
                allAllowed.append(ip)
            }
        }
        return Result(proxy: proxy, warnings: warnings, allowedIPs: allAllowed)
    }

    /// True when `rawLink` is an http(s) URL ending in `.conf` — the
    /// unified importer routes these to WireGuard instead of treating
    /// them as a subscription.
    static func isConfigURL(_ rawLink: String) -> Bool {
        let trimmed = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return false }
        return (components.path as NSString).pathExtension.lowercased() == "conf"
    }

    /// Parsed confirmation draft from config text. Throws the same
    /// localized errors as parseConfig.
    static func parseDraft(_ text: String, suggestedName: String = "") throws -> Draft {
        let result = try parseConfig(text, suggestedName: suggestedName)
        return makeDraft(result, suggestedName: suggestedName)
    }

    /// Parse config text off the main thread; cooperative cancellation
    /// (Task cancelled by the UI) aborts the parse promptly.
    static func parseConfigOffMain(_ text: String, suggestedName: String = "") async throws -> Result {
        let task = Task.detached(priority: .userInitiated) {
            try parseConfig(text, suggestedName: suggestedName)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func parseDraftOffMain(_ text: String, suggestedName: String = "") async throws -> Draft {
        let result = try await parseConfigOffMain(text, suggestedName: suggestedName)
        try Task.checkCancellation()
        return makeDraft(result, suggestedName: suggestedName)
    }

    /// Parsed confirmation draft from pasted text, `wireguard://` /
    /// `wg://` link, or an http(s) `.conf` URL.
    static func draftForLink(_ rawLink: String, suggestedName: String = "") async throws -> Draft {
        let result = try await importLink(rawLink, suggestedName: suggestedName)
        let clean = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let derived: String
        if !clean.isEmpty {
            derived = clean
        } else if !result.proxy.name.isEmpty && result.proxy.name != result.proxy.server {
            derived = result.proxy.name
        } else {
            derived = ""
        }
        return makeDraft(result, suggestedName: derived)
    }

    static func makeDraft(_ result: Result, suggestedName: String = "") -> Draft {
        let proxy = result.proxy
        let names = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        var addresses: [String] = []
        if !proxy.wgIp.isEmpty { addresses.append(proxy.wgIp) }
        if !proxy.wgIpv6.isEmpty { addresses.append(proxy.wgIpv6) }
        let allowed = result.allowedIPs
        let coversV4 = allowed.contains { isDefaultRoute($0, family: 4) }
        let coversV6 = allowed.contains { isDefaultRoute($0, family: 6) }
        let requiresFull = allowed.isEmpty || (coversV4 && coversV6)
        let endpointHost = proxy.server.contains(":") ? "[\(proxy.server)]" : proxy.server
        return Draft(
            suggestedName: names,
            server: "\(endpointHost):\(proxy.port)",
            localAddresses: addresses,
            dns: proxy.wgDns,
            peerCount: 1 + proxy.wireGuardExtraPeers.count,
            requiresFullTunnel: requiresFull,
            suggestedClaims: suggestedClaims(for: proxy),
            warnings: result.warnings,
            proxy: proxy)
    }

    /// Suggested internal subnets: the AllowedIPs of every peer, masked and
    /// without repeats. Default routes are not subnets; when there is nothing
    /// else, the Interface Address values decide.
    /// Explicit prefix lengths are preserved (masked to the network);
    /// a /32 suggests the enclosing /24 and a /128 the enclosing /64,
    /// so the confirmation UI always has an editable starting point.
    static func suggestedClaims(for proxy: CustomProxy) -> [String] {
        let routes = claimsFromAllowedIPs(of: proxy)
        guard routes.isEmpty else { return routes }
        var out: [String] = []
        for raw in [proxy.wgIp, proxy.wgIpv6] where !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = parseCIDR(raw) else { continue }
            let pieces = parsed.cidr.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2, let original = Int(pieces[1]) else { continue }
            let host = String(pieces[0])
            let prefix: Int
            if parsed.family == 4 {
                prefix = original == 32 ? 24 : original
            } else {
                prefix = original == 128 ? 64 : original
            }
            guard prefix > 0, let mask = maskedAddress(host, family: parsed.family, prefix: prefix) else { continue }
            let claim = "\(mask)/\(prefix)"
            if !out.contains(claim) { out.append(claim) }
        }
        return out
    }

    /// The peers' AllowedIPs as claims: masked, without repeats and default routes.
    static func claimsFromAllowedIPs(of proxy: CustomProxy) -> [String] {
        var seen = Set<String>()
        return (proxy.wgAllowedIps + proxy.wireGuardExtraPeers.flatMap(\.allowedIps))
            .compactMap { normalizeClaim($0).claim }
            .filter { seen.insert($0).inserted }
    }

    /// Validate + canonicalize one routing claim. Returns the
    /// canonical network or a Chinese error message.
    static func normalizeClaim(_ raw: String) -> (claim: String?, error: String?) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return (nil, "wg.claim.empty".l10n(zh: "接管网段不能为空")) }
        guard let parsed = parseCIDR(value) else {
            return (nil, "wg.claim.invalid".l10n(zh: "接管网段「%@」无效（需要 IP/前缀，例如 10.0.0.0/24）", value))
        }
        let pieces = parsed.cidr.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard pieces.count == 2, let prefix = Int(pieces[1]) else {
            return (nil, "wg.claim.invalid".l10n(zh: "接管网段「%@」无效（需要 IP/前缀，例如 10.0.0.0/24）", value))
        }
        if prefix == 0 {
            return (nil, "wg.claim.default".l10n(zh: "接管网段「%@」不能是默认路由（0.0.0.0/0 或 ::/0 表示接管其余流量）", value))
        }
        guard let mask = maskedAddress(String(pieces[0]), family: parsed.family, prefix: prefix) else {
            return (nil, "wg.claim.invalid".l10n(zh: "接管网段「%@」无效（需要 IP/前缀，例如 10.0.0.0/24）", value))
        }
        return ("\(mask)/\(prefix)", nil)
    }

    /// AllowedIPs with default routes (prefix 0) removed — the
    /// default claim derivation when a node has no explicit claims.
    static func nonDefaultAllowedIPs(_ ips: [String]) -> [String] {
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

    private static func maskedAddress(_ host: String, family: Int, prefix: Int) -> String? {
        if family == 4 {
            guard (0...32).contains(prefix) else { return nil }
            var addr = in_addr()
            guard inet_pton(AF_INET, host, &addr) == 1 else { return nil }
            var bytes = [UInt8](repeating: 0, count: 4)
            withUnsafeBytes(of: addr) { raw in
                for i in 0..<4 { bytes[i] = raw[i] }
            }
            for bit in 0..<32 where bit >= prefix {
                bytes[bit / 8] &= ~(1 << UInt8(7 - bit % 8))
            }
            return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
        }
        guard family == 6, (0...128).contains(prefix) else { return nil }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, host, &addr) == 1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: addr) { raw in
            for i in 0..<16 { bytes[i] = raw[i] }
        }
        for bit in 0..<128 where bit >= prefix {
            bytes[bit / 8] &= ~(1 << UInt8(7 - bit % 8))
        }
        var out = in6_addr()
        withUnsafeMutableBytes(of: &out) { dst in
            for i in 0..<16 { dst[i] = bytes[i] }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &out, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buffer)
    }

    /// Build a standalone profile YAML for a parsed WireGuard config:
    /// a select group with the node + DIRECT, and rules derived from
    /// AllowedIPs (full tunnel when both families are 0/0, otherwise
    /// one IP-CIDR rule per AllowedIPs entry plus MATCH,DIRECT).
    static func profileYAML(for result: Result) -> String {
        let proxy = result.proxy
        let groupName = proxy.name == "WireGuard 代理" ? "WireGuard 代理组" : "WireGuard 代理"
        let q = CustomProxy.quote
        var out = "# 由 WireGuard 配置导入生成\n"
        out += "proxies:\n" + proxy.yamlLines().joined(separator: "\n") + "\n"
        out += "proxy-groups:\n"
        out += "  - name: \(q(groupName))\n"
        out += "    type: select\n"
        out += "    proxies:\n"
        out += "      - \(q(proxy.name))\n"
        out += "      - DIRECT\n"
        out += "rules:\n"
        let allowed = result.allowedIPs
        let coversV4 = allowed.contains { isDefaultRoute($0, family: 4) }
        let coversV6 = allowed.contains { isDefaultRoute($0, family: 6) }
        if allowed.isEmpty || (coversV4 && coversV6) {
            out += "  - MATCH,\(groupName)\n"
        } else {
            for cidr in allowed {
                let ruleType = cidr.contains(":") ? "IP-CIDR6" : "IP-CIDR"
                out += "  - \(ruleType),\(cidr),\(groupName)\n"
            }
            out += "  - MATCH,DIRECT\n"
        }
        return out
    }

    // MARK: - Helpers

    private static func splitComma(_ value: String) -> [String] {
        value.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func isValidKey(_ text: String) -> Bool {
        WireGuardInjection.normalizedKey(text) != nil
    }

    static func isValidAddressOrCIDR(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        return parseCIDR(value) != nil
    }

    static func isValidHost(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        return !value.contains(where: { $0.isWhitespace || $0 == "," })
    }

    private static func ipFamily(_ host: String) -> Int? {
        let trimmed = host.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, trimmed, &v4) == 1 { return 4 }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &v6) == 1 { return 6 }
        return nil
    }

    private static func parseCIDR(_ raw: String) -> (family: Int, cidr: String)? {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let host = String(parts[0]).trimmingCharacters(in: .whitespaces)
        guard let family = ipFamily(host) else { return nil }
        let maxPrefix = family == 4 ? 32 : 128
        var prefix = maxPrefix
        if parts.count == 2 {
            let text = String(parts[1]).trimmingCharacters(in: .whitespaces)
            guard let value = Int(text), (0...maxPrefix).contains(value) else { return nil }
            prefix = value
        }
        return (family, "\(host)/\(prefix)")
    }

    private static func parseEndpoint(_ raw: String, index: Int) throws -> (String, Int) {
        let value = raw.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else {
                throw ImportError.invalidEndpoint(index, raw)
            }
            let host = String(value[value.index(after: value.startIndex)..<close])
            let rest = String(value[value.index(after: close)...])
            guard rest.hasPrefix(":"), ipFamily(host) == 6,
                  let port = Int(rest.dropFirst()), (1...65535).contains(port) else {
                throw ImportError.invalidEndpoint(index, raw)
            }
            return (host, port)
        }
        let colons = value.filter { $0 == ":" }
        guard colons.count == 1, let colon = value.lastIndex(of: ":") else {
            throw ImportError.invalidEndpoint(index, raw)
        }
        let host = String(value[..<colon]).trimmingCharacters(in: .whitespaces)
        let portText = String(value[value.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, let port = Int(portText), (1...65535).contains(port) else {
            throw ImportError.invalidEndpoint(index, raw)
        }
        return (host, port)
    }

    private static func isSupportedDNS(_ raw: String) -> Bool {
        var item = raw.trimmingCharacters(in: .whitespaces)
        for prefix in ["tcp://", "udp://", "TCP://", "UDP://"] {
            if item.hasPrefix(prefix) { item = String(item.dropFirst(prefix.count)); break }
        }
        if let cut = item.firstIndex(where: { $0 == "#" || $0 == "?" || $0 == "/" }) {
            item = String(item[..<cut])
        }
        guard !item.isEmpty else { return false }
        if item.hasPrefix("[") {
            guard let close = item.firstIndex(of: "]") else { return false }
            let host = String(item[item.index(after: item.startIndex)..<close])
            let rest = String(item[item.index(after: close)...])
            guard ipFamily(host) == 6 else { return false }
            if rest.isEmpty { return true }
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port) else { return false }
            return true
        }
        let colonCount = item.filter { $0 == ":" }.count
        if colonCount == 1, let colon = item.lastIndex(of: ":") {
            let host = String(item[..<colon])
            let portText = String(item[item.index(after: colon)...])
            if let port = Int(portText), (1...65535).contains(port), ipFamily(host) == 4 {
                return true
            }
            return false
        }
        return ipFamily(item) != nil
    }

    private static func isDefaultRoute(_ cidr: String, family: Int) -> Bool {
        guard let parsed = parseCIDR(cidr), parsed.family == family else { return false }
        if family == 4 { return parsed.cidr == "0.0.0.0/0" }
        return parsed.cidr == "::/0"
    }

    private static func isAmneziaKey(_ key: String) -> Bool {
        if key == "itime" || key == "init" { return true }
        if key.hasPrefix("h") && key.count == 2, let n = Int(key.dropFirst()), (1...4).contains(n) { return true }
        if key.hasPrefix("i") && key.count == 2, let n = Int(key.dropFirst()), (1...5).contains(n) { return true }
        if key.hasPrefix("j") && (key == "jc" || key == "jmin" || key == "jmax") { return true }
        if ["s1", "s2", "s3", "s4"].contains(key) { return true }
        return false
    }
}

/// Bounded local-file reader for UI file imports. Checks the on-disk size
/// before reading and never reads more than 1 MB + 1 byte, so an oversized
/// file is rejected without loading it fully into memory.
enum LocalImportFile {
    static let maxBytes = 1024 * 1024

    struct Failure: Error, Equatable {
        enum Kind: Equatable { case empty, tooLarge }
        let kind: Kind
    }

    static func read(at url: URL) throws -> Data {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize, size > maxBytes {
            throw Failure(kind: .tooLarge)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        if data.count > maxBytes { throw Failure(kind: .tooLarge) }
        if data.isEmpty { throw Failure(kind: .empty) }
        return data
    }
}


// MARK: - Home subnet (reaching a NAS or computer behind the peer)

/// One WireGuard node as the home-subnet question sees it, whether it is kept
/// as a form proxy or as a raw definition.
struct WireGuardHomeNode: Equatable {
    var addresses: [String]
    var dns: [String]
    var claims: [String]
    /// AllowedIPs of every peer, in order.
    var peers: [[String]]
    /// Endpoint of every peer, same order.
    var servers: [String]
    var dismissed: Bool

    init(_ proxy: CustomProxy) {
        addresses = [proxy.wgIp, proxy.wgIpv6].filter { !$0.isEmpty }
        dns = proxy.wgDns
        claims = proxy.effectiveWireGuardClaims
        peers = [proxy.wgAllowedIps] + proxy.wireGuardExtraPeers.map(\.allowedIps)
        servers = [Self.endpoint(proxy.server, proxy.port)]
            + proxy.wireGuardExtraPeers.map { Self.endpoint($0.server, $0.port) }
        dismissed = proxy.wgHomeSubnetDismissed == true
    }

    init(raw dict: [String: JSONValue]) {
        func strings(_ value: JSONValue?) -> [String] {
            if let array = value?.arrayValue { return array.compactMap(\.stringValue) }
            return value?.stringValue.map { [$0] } ?? []
        }
        func port(_ value: JSONValue?) -> Int {
            if case .int(let number)? = value { return Int(number) }
            if case .double(let number)? = value { return Int(number) }
            return 0
        }
        addresses = (strings(dict["ip"]) + strings(dict["ipv6"])).filter { !$0.isEmpty }
        dns = strings(dict["dns"])
        let nested = dict["peers"]?.arrayValue?.compactMap(\.objectValue) ?? []
        let all = nested.isEmpty ? [dict] : nested
        peers = all.map { strings($0["allowed-ips"]) }
        servers = all.map { Self.endpoint($0["server"]?.stringValue ?? "", port($0["port"])) }
        claims = dict["claims"]?.arrayValue?.compactMap(\.stringValue)
            ?? WireGuardImport.nonDefaultAllowedIPs(peers.flatMap { $0 })
        if case .bool(true)? = dict[WireGuardInjection.homeSubnetDismissedKey] { dismissed = true } else { dismissed = false }
    }

    private static func endpoint(_ server: String, _ port: Int) -> String {
        server.contains(":") ? "[\(server)]:\(port)" : "\(server):\(port)"
    }

    /// Nothing at home is taken over and the user has not said that is fine.
    var needsQuestion: Bool { !dismissed && !WireGuardHomeSubnet.hasHome(claims: claims, addresses: addresses) }

    var suggestion: String? { WireGuardHomeSubnet.suggestion(dns: dns, addresses: addresses) }
}

enum WireGuardHomeSubnet {
    private static let privateRanges = NetworkRouting.privateLANCIDRs + ["fc00::/7"]

    /// The subnets the tunnel itself lives in: a bare host address stands for
    /// the /24 (or /64) around it, like the suggested claims.
    private static func tunnelSubnets(_ addresses: [String]) -> [String] {
        addresses.compactMap { raw in
            let host = raw.split(separator: "/").first.map(String.init) ?? raw
            let bits = host.contains(":") ? 128 : 32
            let prefix = raw.split(separator: "/").dropFirst().first.flatMap { Int($0) } ?? bits
            let wide = prefix == bits ? (bits == 32 ? 24 : 64) : prefix
            return WireGuardImport.normalizeClaim("\(host)/\(wide)").claim
        }
    }

    /// True for a private subnet that is not just the tunnel's own.
    static func isHome(_ claim: String, addresses: [String]) -> Bool {
        guard let claim = WireGuardImport.normalizeClaim(claim).claim,
              privateRanges.contains(where: { NetworkRouting.covers($0, claim) || NetworkRouting.covers(claim, $0) }),
              !tunnelSubnets(addresses).contains(where: { NetworkRouting.covers($0, claim) }) else { return false }
        // 10.8.0.0/16 around 10.8.0.2 is still the tunnel; 10.0.0.0/8 reaches further.
        let prefix = claim.split(separator: "/").last.flatMap { Int($0) } ?? 0
        let holdsOwnAddress = addresses.contains { raw in
            let host = raw.split(separator: "/").first.map(String.init) ?? raw
            return NetworkRouting.covers(claim, "\(host)/\(host.contains(":") ? 128 : 32)")
        }
        return !(holdsOwnAddress && prefix >= 16)
    }

    static func hasHome(claims: [String], addresses: [String]) -> Bool {
        claims.contains { isHome($0, addresses: addresses) }
    }

    /// The /24 of the first private IPv4 DNS server. A DNS server inside the
    /// tunnel subnet says nothing about the home network, so it is skipped.
    static func suggestion(dns: [String], addresses: [String]) -> String? {
        for raw in dns {
            var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let scheme = host.range(of: "://") { host = String(host[scheme.upperBound...]) }
            host = String(host.prefix { $0.isNumber || $0 == "." })
            guard let subnet = WireGuardImport.normalizeClaim("\(host)/24").claim,
                  NetworkRouting.privateLANCIDRs.contains(where: { NetworkRouting.covers($0, subnet) }),
                  isHome(subnet, addresses: addresses) else { continue }
            return subnet
        }
        return nil
    }

    // MARK: Which peer a subnet belongs to

    /// The peer WireGuard would send `claim` to: the longest AllowedIPs entry
    /// that covers it. A single peer takes everything (the core ignores its list).
    static func owner(of claim: String, peers: [[String]]) -> Int? {
        if peers.count == 1 { return 0 }
        var best: (index: Int, prefix: Int)?
        for (index, allowed) in peers.enumerated() {
            for raw in allowed {
                let entry = raw.contains("/") ? raw : raw + (raw.contains(":") ? "/128" : "/32")
                guard NetworkRouting.covers(entry, claim),
                      let prefix = entry.split(separator: "/").last.flatMap({ Int($0) }),
                      prefix > (best?.prefix ?? -1) else { continue }
                best = (index, prefix)
            }
        }
        return best?.index
    }

    /// AllowedIPs after giving `claim` to one peer. A subnet has one owner in
    /// WireGuard, so the same entry goes away elsewhere.
    static func assign(_ claim: String, to index: Int, peers: [[String]]) -> [[String]] {
        guard peers.indices.contains(index), let claim = WireGuardImport.normalizeClaim(claim).claim else { return peers }
        var out = peers
        for other in out.indices where other != index {
            out[other].removeAll { WireGuardImport.normalizeClaim($0).claim == claim }
        }
        let covered = out[index].contains { NetworkRouting.covers($0, claim) }
        // An empty list on a single peer already means everything.
        if covered && owner(of: claim, peers: out) == index || (out.count == 1 && out[0].isEmpty) { return out }
        out[index].append(claim)
        return out
    }

    /// Gives subnets the user added to their peer: the chosen one, else the one
    /// that already covers them. Nil when a subnet would end up with no peer.
    static func assigning(_ added: [String: Int?], peers: [[String]]) -> [[String]]? {
        var out = peers
        for claim in added.keys.sorted() {
            guard let index = (added[claim] ?? nil) ?? owner(of: claim, peers: out) else { return nil }
            out = assign(claim, to: index, peers: out)
        }
        return out
    }

    static func setPeers(_ peers: [[String]], on proxy: inout CustomProxy) {
        guard peers.count == 1 + proxy.wireGuardExtraPeers.count else { return }
        proxy.wgAllowedIps = peers[0]
        guard var extras = proxy.wgExtraPeers else { return }
        for index in extras.indices { extras[index].allowedIps = peers[index + 1] }
        proxy.wgExtraPeers = extras
    }

    static func setPeers(_ peers: [[String]], onRaw dict: inout [String: JSONValue]) {
        if var nested = dict["peers"]?.arrayValue, nested.count == peers.count, !nested.isEmpty {
            for index in nested.indices {
                guard case .object(var peer) = nested[index] else { continue }
                peer["allowed-ips"] = .array(peers[index].map(JSONValue.string))
                nested[index] = .object(peer)
            }
            dict["peers"] = .array(nested)
        } else if peers.count == 1, !peers[0].isEmpty {
            dict["allowed-ips"] = .array(peers[0].map(JSONValue.string))
        }
    }

    /// A second scan replaces the peers of a saved node: subnets the user gave
    /// to one of them go back to the peer with the same public key.
    static func keepingOwners(of claims: [String], from existing: CustomProxy, in proxy: CustomProxy) -> CustomProxy {
        let newKeys = [proxy.wgPublicKey] + proxy.wireGuardExtraPeers.map(\.publicKey)
        let oldKeys = [existing.wgPublicKey] + existing.wireGuardExtraPeers.map(\.publicKey)
        let oldPeers = WireGuardHomeNode(existing).peers
        var peers = WireGuardHomeNode(proxy).peers
        guard peers.count > 1 else { return proxy }
        for claim in claims where owner(of: claim, peers: peers) == nil {
            guard let old = owner(of: claim, peers: oldPeers), oldKeys.indices.contains(old),
                  let index = newKeys.firstIndex(of: oldKeys[old]) else { continue }
            peers = assign(claim, to: index, peers: peers)
        }
        var out = proxy
        setPeers(peers, on: &out)
        return out
    }
}

// MARK: - Manual WireGuard save rollback

extension CustomProxyStore {
    /// Persist a hand-edited WireGuard node and run `prepare`. If prepare
    /// fails the store is restored to its pre-save contents, so the node
    /// is not left behind claiming to be saved and a retry cannot create
    /// a duplicate.
    static func saveManualWireGuardNode(_ saved: CustomProxy,
                                        in store: CustomProxyStore,
                                        prepare: () async -> WireGuardApplyResult) async -> WireGuardApplyResult {
        let previousProxies = store.proxies
        let previousRaw = store.rawProxies
        if let index = store.proxies.firstIndex(where: { $0.id == saved.id }) {
            store.proxies[index] = saved
        } else {
            store.proxies.append(saved)
        }
        do {
            try store.save()
        } catch {
            store.proxies = previousProxies
            store.rawProxies = previousRaw
            return .failure(String(format: "customProxy.saveFailed".l10n, error.localizedDescription))
        }
        let result = await prepare()
        if case .failure = result {
            store.proxies = previousProxies
            store.rawProxies = previousRaw
            try? store.save()
        }
        return result
    }
}

extension Notification.Name {
    /// Posted by CustomProxyStore.save() after writing proxies to the App
    /// Group, so every view holding its own store instance (WireGuardPage
    /// vs the AddNetworkSheet it presents) and NetworkStore's home cards
    /// reload immediately instead of showing a stale list.
    static let customProxyStoreDidChange = Notification.Name("CustomProxyStore.didChange")
}

/// Settles a download-confirmation continuation exactly once: a missing
/// presenter, a dismissed alert, a timeout, or a button tap all finish
/// with false/true instead of hanging the caller.
/// On the main actor: `present` shows an alert, and UIKit stops the app when
/// that happens on any other thread.
@MainActor
final class DownloadConfirmationGate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var settled = false
    private var timeout: DispatchWorkItem?
    private(set) var finished = false

    func wait(timeoutSeconds: TimeInterval,
              shouldTimeout: @escaping () -> Bool,
              present: (@escaping (Bool) -> Void) -> Void) async -> Bool {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            present { [weak self] value in self?.finish(value) }
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    if shouldTimeout() { self?.finish(false) }
                }
            }
            timeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)
        }
    }

    func finish(_ value: Bool) {
        guard !settled else { return }
        settled = true
        finished = true
        timeout?.cancel()
        timeout = nil
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: value)
    }
}
