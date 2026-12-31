import Foundation

// Compiled by tools/test_ui_localization.py with the real string tables next
// to the binary, so Bundle.main resolves them like in the app.

enum ConfigStore {
    static let overridesFileName = "overrides.json"
    static let customProxiesFileName = "custom-proxies.json"
    static let filterOverridesFileName = "filter-overrides.json"
    static let rawProxiesFileName = "custom-proxies-raw.json"
    static func sharedFileURL(name: String) -> URL? { nil }
}
enum YAMLValue {
    static func proxyItemLines(for definition: JSONValue, indent: Int) -> [String] { [] }
    static func lines(for value: JSONValue, indent: Int) -> [String] { [] }
}
enum WireGuardApplyResult: Equatable {
    case success(warnings: [String])
    case failure(String)
}
struct StubCapabilities {
    var congestionControllers: [String]?
}
final class ConcordClient {
    enum Mode { case live, sample }
    var mode = Mode.live
    var applies = 0
    func configApply(profilePath: String?) async throws -> Int { applies += 1; return applies }
    func coreCapabilities() async throws -> StubCapabilities { StubCapabilities() }
}
@MainActor
final class TunnelManager {
    static let shared = TunnelManager()
    var isRunning = true
}

func require(_ condition: Bool, _ message: String) {
    if !condition {
        print("FAIL: \(message)")
        exit(1)
    }
}

func hasChinese(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
}

@main
struct UILocalizationTests {
    static func main() async {
        if CommandLine.arguments.contains("override") {
            await overrideApply()
            return
        }
        let english = LocalizationManager.shared.language == "en"
        var node = CustomProxy(name: "demo", type: "wireguard")
        node.server = "vpn.example.com"
        node.port = 51820
        node.wgPrivateKey = Data(repeating: 1, count: 32).base64EncodedString()
        node.wgPublicKey = Data(repeating: 2, count: 32).base64EncodedString()
        node.wgIp = "10.0.0.2/32"
        require(CustomProxyStore.validateWireGuardProxy(node) == nil, "base node is valid")
        func broken(_ change: (inout CustomProxy) -> Void) -> String {
            var copy = node
            change(&copy)
            return CustomProxyStore.validateWireGuardProxy(copy) ?? ""
        }
        let messages: [(String, String)] = [
            ("empty claim", WireGuardImport.normalizeClaim("").error ?? ""),
            ("bad claim", WireGuardImport.normalizeClaim("abc").error ?? ""),
            ("default route claim", WireGuardImport.normalizeClaim("0.0.0.0/0").error ?? ""),
            ("missing name", broken { $0.name = "" }),
            ("name with comma", broken { $0.name = "a,b" }),
            ("built-in name", broken { $0.name = "DIRECT" }),
            ("private key", broken { $0.wgPrivateKey = "abc" }),
            ("host", broken { $0.server = "a b" }),
            ("port", broken { $0.port = 70000 }),
            ("AllowedIPs", broken { $0.wgAllowedIps = ["10.0.0.0/99"] }),
            ("not a config", WireGuardImport.ImportError.notWireGuardText.localizedDescription),
            ("too large", WireGuardImport.ImportError.fileTooLarge.localizedDescription),
            ("endpoint", WireGuardImport.ImportError.invalidEndpoint(2, "x").localizedDescription),
        ]
        for (label, message) in messages {
            require(!message.isEmpty, "\(label): an error is reported")
            require(hasChinese(message) != english, "\(label): wrong language: \(message)")
            require(!message.contains("%"), "\(label): unfilled placeholder: \(message)")
        }
        require(messages[1].1.contains("abc") && messages[12].1.contains("2") && messages[12].1.contains("x"),
                "arguments are shown")
        print("PASS: \(messages.count) WireGuard errors in \(english ? "English" : "Chinese")")
    }

    /// Opening and leaving an override page must not claim "saved" or reload
    /// the running tunnel; an edit must still be applied once.
    @MainActor
    static func overrideApply() async {
        let client = ConcordClient()
        let store = OverrideStore(client: client)
        defer { UserDefaults.standard.removeObject(forKey: "ConcordiOS.overrides.v1") }
        await store.applyOverridesIfEdited()
        require(store.applyMessage == nil && client.applies == 0, "no edit: no message, no config.apply")
        store.setValue(scope: nil, section: .dns, key: "ipv6", value: .bool(true))
        await store.applyOverridesIfEdited()
        require(store.applyMessage != nil && client.applies == 1, "edit: applied and reported")
        await store.applyOverridesIfEdited()
        require(store.applyMessage == nil && client.applies == 1, "next visit without an edit: nothing again")
        print("PASS: override pages apply only after an edit")
    }
}
