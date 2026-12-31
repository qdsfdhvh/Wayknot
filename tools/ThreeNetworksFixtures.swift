import Foundation

// Compiles with the production StashCompat, WireGuardInjection, NetworkRouting and
// the PacketTunnelProvider apply-envelope helpers extracted verbatim by the test script.
@main
struct ThreeNetworksFixtures {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            fputs("usage: ThreeNetworksFixtures <jobs.json>\n", stderr)
            exit(2)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let jobs = root["jobs"] as? [[String: Any]] else {
            fputs("bad jobs json\n", stderr)
            exit(2)
        }
        var report: [[String: Any]] = []
        for job in jobs {
            let name = job["name"] as? String ?? "?"
            let sourcePath = job["sourcePath"] as! String
            let outputPath = job["outputPath"] as! String
            let source = try String(contentsOfFile: sourcePath, encoding: .utf8)
            let compat = StashCompat.transform(source)
            try compat.text.write(toFile: sourcePath, atomically: true, encoding: .utf8)
            let definitions = (job["wireguardDefinitions"] as? [[String: Any]] ?? []).map {
                ($0["name"] as? String ?? "", $0)
            }
            let analysis = WireGuardInjection.analyze(sourceText: compat.text, definitions: definitions)
            let switches = NetworkRouting.decodeSwitches(json: job["switches"] as? [String: Any])
            let mesh = job["mesh"] as? [String: Any]
            let proxyMode = job["proxyMode"] as? String ?? "rule"
            let baseRules = job["baseRules"] as? [String] ?? []
            let plan = NetworkRouting.applyPlan(
                switches: switches, mesh: mesh, proxyMode: proxyMode,
                baseRules: baseRules, injectableNodeNames: analysis.injectableNames,
                profilePath: sourcePath)
            var overlay = job["overlayExtras"] as? [String: Any] ?? [:]
            if !plan.rules.isEmpty { overlay["rules"] = plan.rules }
            if let mode = NetworkRouting.applyMode(plan: plan.mode, general: job["general"] as? [String: Any]) { overlay["mode"] = mode }
            let appDns = job["overlayDns"] as? [String: Any]
            let preference = job["dnsPreference"] as? String
            let moduleNetwork = job["moduleNetwork"] as? [String: Any]
            let dnsOverrides = job["dnsOverrides"] as? [String: Any]
            let policy = DnsPolicy.effective(
                profileText: compat.text, appDns: appDns, preference: preference,
                moduleNetwork: moduleNetwork, overrides: dnsOverrides,
                listen: job["dnsListen"] as? String ?? "", cacheMaxSize: job["cacheMaxSize"] as? Int)
            overlay["dns"] = policy.dns
            if let mesh { overlay["mesh"] = mesh }
            let selection = job["selection"] as? [String: String] ?? [:]
            let options = job["options"] as? [String: Any] ?? [:]
            let params = Tunnel.composeApplyParams(
                profilePath: sourcePath, overlay: overlay, selection: selection,
                options: options, wireGuardPatch: analysis.patch)
            try JSONSerialization.data(withJSONObject: params, options: [.prettyPrinted])
                .write(to: URL(fileURLWithPath: outputPath), options: .atomic)
            report.append([
                "name": name,
                "injectable": analysis.injectableNames.sorted(),
                "patchEntries": analysis.patch.count,
                "mode": plan.mode as Any? ?? NSNull(),
                "rules": plan.rules,
                "warnings": compat.warnings,
                "overlayDnsPresent": job["overlayDns"] != nil,
                "dnsSource": policy.source,
                "effectiveDns": policy.dns,
            ])
        }
        let out = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(out)
    }
}
