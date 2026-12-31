import Foundation

/// Short device names: iOS completes a single-label name (`my-mac`) with the
/// VPN's search domains, so the tailnet's own suffix has to be one of them.
///
/// The network settings are applied before the tailnet is up, so the suffix
/// is the one the last session recorded. It is used only while the core still
/// remembers it too: the core drops it from its own file on logout, on another
/// account, and when MagicDNS is off.
enum TailnetSearchDomain {
    /// App Group file holding nothing but the suffix.
    static let fileName = "tailnet-search-domain.txt"
    /// The core's list of suffixes the tailnet resolves (mesh/src/remembered.rs),
    /// in the default state directory; the app never sets another one.
    static let coreSuffixesPath = "tailscale/concord-suffixes.json"

    enum Change: Equatable {
        case keep
        case clear
        case store(String)
    }

    /// What a `mesh.watch` status says about the recorded suffix. A stopping or
    /// starting node says nothing about the account, so the record stays.
    static func change(for status: Any) -> Change {
        guard let status = status as? [String: Any],
              let state = (status["state"] as? String)?.lowercased() else { return .keep }
        switch state {
        case "running":
            guard let own = status["own"] as? [String: Any] else { return .keep }
            // "phone.example.ts.net" -> "example.ts.net"
            let name = own["dnsName"] as? String ?? ""
            guard let dot = name.firstIndex(of: "."),
                  let suffix = normalized(String(name[name.index(after: dot)...])) else { return .clear }
            return .store(suffix)
        case "needslogin", "needsapproval", "needsmachineauth":
            return .clear
        default:
            return .keep
        }
    }

    /// The search domains for this connection, nil for none.
    /// - Parameters:
    ///   - mesh: mesh.json, the Tailscale settings.
    ///   - held: the core's remembered suffixes, nil when it has none.
    static func searchDomains(mesh: [String: Any]?, dnsHijack: Bool,
                              recorded: String?, held: [String]?) -> [String]? {
        guard dnsHijack, isEnabled(mesh),
              let suffix = recorded.flatMap(normalized),
              (held ?? []).contains(where: { normalized($0) == suffix }) else { return nil }
        return [suffix]
    }

    static func isEnabled(_ mesh: [String: Any]?) -> Bool {
        (mesh?["tailscale"] as? [String: Any])?["enable"] as? Bool ?? false
    }

    /// Lowercase without the root dot; nil unless it is a domain of at least
    /// two labels. A single label would complete names under a whole TLD.
    static func normalized(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, labels.count >= 2,
              labels.allSatisfy(isLabel),
              labels.last?.allSatisfy(\.isNumber) == false else { return nil }
        return name
    }

    private static func isLabel(_ label: Substring) -> Bool {
        (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
            && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
}

/// The two files behind the rules above, in the App Group directory.
struct TailnetSearchDomainStore {
    let container: URL
    private var file: URL { container.appendingPathComponent(TailnetSearchDomain.fileName) }

    func note(status: Any) {
        let change = TailnetSearchDomain.change(for: status)
        guard change != .keep else { return }
        let recorded = try? String(contentsOf: file, encoding: .utf8)
        switch change {
        case .store(let suffix) where suffix != recorded:
            try? Data(suffix.utf8).write(to: file, options: .atomic)
        case .clear where recorded != nil:
            try? FileManager.default.removeItem(at: file)
        default:
            break
        }
    }

    func searchDomains(mesh: [String: Any]?, dnsHijack: Bool) -> [String]? {
        // Tailscale switched off: the next account starts without a record.
        if mesh != nil, !TailnetSearchDomain.isEnabled(mesh) {
            try? FileManager.default.removeItem(at: file)
        }
        let core = container.appendingPathComponent(TailnetSearchDomain.coreSuffixesPath)
        let held = (try? Data(contentsOf: core)).flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        return TailnetSearchDomain.searchDomains(
            mesh: mesh, dnsHijack: dnsHijack,
            recorded: try? String(contentsOf: file, encoding: .utf8), held: held)
    }
}
