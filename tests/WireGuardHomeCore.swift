import Foundation

// Turns the scenarios of tools/test_wireguard_home_core.py into what the
// extension sends to the core, with the production import, routing, DNS and
// compose code. Reports what the app shows and which addresses enter the tunnel.
@main
struct WireGuardHomeCore {
    static func main() throws {
        let input = URL(fileURLWithPath: CommandLine.arguments[1])
        let jobs = try JSONSerialization.jsonObject(with: Data(contentsOf: input)) as! [[String: Any]]
        var report: [[String: Any]] = []
        for job in jobs {
            var draft = try WireGuardImport.parseDraft(job["conf"] as! String, suggestedName: "wg-home")
            var claims = draft.suggestedClaims
            let imported = try HomeAPI.save(draft, claims: claims)
            if job["answer"] as? Bool == true {
                let subnet = HomeAPI.suggestion(imported).map { [$0] } ?? []
                if let proxy = HomeAPI.add(subnet, peer: job["peer"] as? Int, to: draft.proxy) {
                    draft.proxy = proxy
                    claims = subnet + claims
                }
            }
            let proxy = try HomeAPI.save(draft, claims: claims)
            let route = HomeAPI.route(proxy)
            let profile = StashCompat.transform(try String(contentsOfFile: job["profile"] as! String, encoding: .utf8)).text
            let analysis = WireGuardInjection.analyze(sourceText: profile, records: [HomeAPI.record(proxy)])
            let switches = NetworkRouting.decodeSwitches(json: [
                "proxy": job["proxy"] as! Bool, "wireguard": true, "rest": job["rest"] as! String, "restNode": "wg-home",
                "wireguardRoutes": [["name": route.name, "allowedIPs": route.allowedIPs, "claims": route.claims] as [String: Any]],
            ])
            let plan = NetworkRouting.applyPlan(switches: switches, mesh: nil, proxyMode: "rule",
                                                baseRules: job["addedRules"] as! [String],
                                                injectableNodeNames: analysis.injectableNames)
            var overlay: [String: Any] = ["ipv6": job["ipv6"] as! Bool, "log-level": "debug"]
            if !plan.rules.isEmpty { overlay["rules"] = plan.rules }
            if let mode = plan.mode { overlay["mode"] = mode }
            overlay["dns"] = DnsPolicy.effective(profileText: profile, appDns: nil, preference: nil, moduleNetwork: nil,
                                                 overrides: nil, listen: "", cacheMaxSize: nil).dns
            let source = job["source"] as! String
            try profile.write(toFile: source, atomically: true, encoding: .utf8)
            let params = Tunnel.composeApplyParams(profilePath: source, overlay: overlay, selection: [:], options: [:],
                                                   wireGuardPatch: analysis.patch)
            try JSONSerialization.data(withJSONObject: params).write(to: URL(fileURLWithPath: job["apply"] as! String))
            let active = NetworkRouting.activeWireGuardCIDRs(switches: switches, injectableNodeNames: analysis.injectableNames)
            let exclusions = HomeAPI.exclusions(user: [], wg: active, ts: [], rest: plan.effectiveRest)
            report.append(["asked": HomeAPI.asks(imported), "claims": route.claims, "exclusions": exclusions,
                           "enters": HomeAPI.enters("192.168.77.10", exclusions: exclusions)])
        }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report))
    }
}
