import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data("FAILED: \(message)\n".utf8))
        exit(1)
    }
}

func mesh(_ enabled: Bool) -> [String: Any] { ["tailscale": ["enable": enabled]] }
func status(_ state: String, _ dnsName: String? = nil) -> [String: Any] {
    var value: [String: Any] = ["state": state, "network": "tailscale"]
    if let dnsName { value["own"] = ["dnsName": dnsName] }
    return value
}

@main struct TailnetNamesTests {
    static func main() throws {
        rules()
        try sessions()
        print("PASS: tailnet search domain")
    }

    static func rules() {
        func domains(_ mesh: [String: Any]?, hijack: Bool = true, recorded: String? = "tail.example",
                     held: [String]? = ["64.100.in-addr.arpa", "tail.example"]) -> [String]? {
            TailnetSearchDomain.searchDomains(mesh: mesh, dnsHijack: hijack, recorded: recorded, held: held)
        }
        expect(domains(mesh(true)) == ["tail.example"], "on, logged in, MagicDNS")
        expect(domains(mesh(false)) == nil, "Tailscale off")
        expect(domains(nil) == nil, "Tailscale never set up")
        expect(domains(mesh(true), hijack: false) == nil, "DNS hijacking off")
        expect(domains(mesh(true), recorded: nil) == nil, "never logged in")
        expect(domains(mesh(true), held: nil) == nil, "logged out: the core forgot its suffixes")
        expect(domains(mesh(true), held: ["corp.example"]) == nil, "MagicDNS off: only split DNS is left")
        expect(domains(mesh(true), held: ["other.example"]) == nil, "another account")
        expect(domains(mesh(true), recorded: "Tail.Example.", held: ["tail.example"]) == ["tail.example"],
               "root dot and capitals in the record")
        expect(domains(mesh(true), held: ["TAIL.example."]) == ["tail.example"], "root dot and capitals in the core's list")

        for bad in ["", ".", "ts", "ts.", "a..example", ".tail.example", "tail.example..", "-a.example", "a-.example",
                    "a b.example", "tail.example\nx", "täil.example", "a_b.example", "10.0.0.1", "*.example",
                    String(repeating: "a", count: 64) + ".example",
                    Array(repeating: "abcdefg", count: 33).joined(separator: ".")] {
            expect(TailnetSearchDomain.normalized(bad) == nil, "invalid suffix \(bad.debugDescription)")
            expect(domains(mesh(true), recorded: bad, held: [bad]) == nil, "invalid suffix is not set: \(bad.debugDescription)")
        }

        expect(TailnetSearchDomain.change(for: status("running", "Phone.Tail.Example.")) == .store("tail.example"), "logged in")
        expect(TailnetSearchDomain.change(for: status("running", "phone")) == .clear, "a device without a suffix")
        expect(TailnetSearchDomain.change(for: status("running", "")) == .clear, "a device without a name")
        for state in ["needslogin", "needsLogin", "needsapproval", "needsmachineauth"] {
            expect(TailnetSearchDomain.change(for: status(state, "phone.tail.example")) == .clear, "\(state) forgets")
        }
        for state in ["starting", "stopped", "failed"] {
            expect(TailnetSearchDomain.change(for: status(state)) == .keep, "\(state) keeps the last account")
        }
        expect(TailnetSearchDomain.change(for: ["x"]) == .keep, "an unreadable status")
    }

    /// The same through the files, connection after connection.
    static func sessions() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent("tailscale"), withIntermediateDirectories: true)
        let store = TailnetSearchDomainStore(container: home)
        let record = home.appendingPathComponent(TailnetSearchDomain.fileName)
        func core(_ suffixes: [String]?) throws {
            let file = home.appendingPathComponent(TailnetSearchDomain.coreSuffixesPath)
            guard let suffixes else { return try FileManager.default.removeItem(at: file) }
            try JSONEncoder().encode(suffixes).write(to: file)
        }
        func connect(_ on: Bool = true) -> [String]? { store.searchDomains(mesh: mesh(on), dnsHijack: true) }

        expect(connect() == nil, "first connection: nothing known yet")
        store.note(status: status("running", "phone.first.example"))
        try core(["first.example"])
        expect(try String(contentsOf: record, encoding: .utf8) == "first.example", "only the suffix is stored")
        store.note(status: status("stopped"))
        expect(connect() == ["first.example"], "next connection")

        store.note(status: status("needslogin"))
        expect(!FileManager.default.fileExists(atPath: record.path), "logout removes the record")
        expect(connect() == nil, "after logout")

        store.note(status: status("running", "phone.second.example"))
        expect(connect() == nil, "new account before the core remembered it")
        try core(["second.example"])
        expect(connect() == ["second.example"], "new account")

        expect(store.searchDomains(mesh: nil, dnsHijack: true) == nil, "unreadable settings")
        expect(connect() == ["second.example"], "unreadable settings do not lose the record")
        expect(connect(false) == nil, "Tailscale off")
        expect(!FileManager.default.fileExists(atPath: record.path), "Tailscale off removes the record")
        expect(connect() == nil, "on again: waits for the tailnet to report")

        store.note(status: status("running", "phone.second.example"))
        try core(nil)
        expect(connect() == nil, "the core forgot: a logout the extension did not see")
    }
}
