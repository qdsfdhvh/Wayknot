import Foundation
#if canImport(Darwin)
import Darwin
#endif

@main
struct WireGuardScanPerf {
    static func main() {
        var source = "mode: rule\nproxies:\n"
        for i in 0..<48 {
            source += "  - name: sub\(i)\n    type: ss\n    server: 198.51.100.\(i % 200 + 1)\n    port: 8388\n    cipher: aes-128-gcm\n    password: fake-password\n"
        }
        source += "proxy-groups:\n"
        for g in 0..<13 {
            source += "  - name: GROUP\(g)\n    type: select\n    proxies:\n"
            for i in 0..<4 { source += "      - sub\(i)\n" }
        }
        source += "rules:\n"
        for i in 0..<650 {
            source += "  - DOMAIN-SUFFIX,site\(i).example,DIRECT\n"
        }
        let start = Date()
        let analysis = WireGuardInjection.analyze(sourceText: source, requestedNames: [])
        let analyzeMs = Date().timeIntervalSince(start) * 1000
        precondition(!analysis.degraded, "48/13/650 fixture parses")
        precondition(analysis.existingSubscriptionNames.count == 48, "all subscription names captured")
        precondition(analysis.existingGroupNames.count == 13, "all group names captured")
        var index = WireGuardNameIndex(local: ["home"])
        index.group = analysis.existingGroupNames
        index.subscription = analysis.existingSubscriptionNames
        let checkStart = Date()
        var hits = 0
        for i in 0..<10_000 {
            if index.conflict(for: "sub\(i % 48)") != nil { hits += 1 }
            if index.conflict(for: "GROUP\(i % 13)") != nil { hits += 1 }
            if index.conflict(for: "free\(i)") == nil { hits += 1 }
        }
        let checkMs = Date().timeIntervalSince(checkStart) * 1000
        precondition(hits == 30_000, "all lookups resolved")
        precondition(index.conflict(for: "sub0") == .subscription, "subscription conflict kind")
        precondition(index.conflict(for: "GROUP0") == .group, "group conflict kind")
        precondition(index.availableName(base: "GROUP0") == "GROUP0 2", "auto rename group collision")
        unconditionally("SCAN PERF 48 nodes / 13 groups / 650 rules: analyze %.1f ms, 30000 name checks %.1f ms", analyzeMs, checkMs)
        precondition(analyzeMs < 500, "single config analysis should stay under 500ms")
        precondition(checkMs < 500, "set-based name checks should stay under 500ms")
        print("PASS: large config name snapshot timing")
    }

    static func unconditionally(_ format: String, _ args: CVarArg...) {
        print(String(format: format, arguments: args))
    }
}
