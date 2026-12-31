import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Time this process used the processor; other work on the machine does not count.
func processorMs() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
}

@main
struct WireGuardInjectionPerf {
    static func main() {
        var source = "mode: rule\nproxies:\n"
        source.reserveCapacity(5_000_000)
        for i in 0..<5_000 {
            source += "  - name: node\(i)\n    type: direct\n"
        }
        source += "proxy-groups:\n  - name: PROXY\n    type: select\n    proxies:\n"
        for i in 0..<5_000 {
            source += "      - node\(i)\n"
        }
        source += "rules:\n"
        for i in 0..<50_000 {
            source += "  - DOMAIN-SUFFIX,site\(i).example,DIRECT\n"
        }
        let record = WireGuardProxyRecord(
            name: "work", type: "wireguard", server: "203.0.113.1", port: 51820, udp: true,
            wgPrivateKey: String(repeating: "A", count: 43) + "=",
            wgPublicKey: String(repeating: "B", count: 43) + "=",
            wgIp: "10.0.0.2/32", wgAllowedIps: ["0.0.0.0/0"])
        let start = Date()
        let analysis = WireGuardInjection.analyze(sourceText: source, records: [record])
        let elapsedMs = Date().timeIntervalSince(start) * 1000
        let compatStart = processorMs()
        let compat = StashCompat.transform(source)
        let compatMs = processorMs() - compatStart
        precondition(!compat.changed, "perf fixture has no Stash-only fields")
        precondition(compatMs < 250, "StashCompat no-op scan must stay fast: \(compatMs) ms")
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
#if canImport(Darwin)
        let peakMB = Double(usage.ru_maxrss) / 1_048_576.0
#else
        let peakMB = Double(usage.ru_maxrss) / 1024.0
#endif
        precondition(!analysis.degraded, "perf fixture should parse")
        precondition(analysis.injectableNames == ["work"], "perf fixture injectable")
        precondition(analysis.patch.contains {
            ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxies"
        }, "perf fixture patch")
        print(String(format: "PERF 5000 proxies + 50000 rules: %.1f ms, peak RSS %.1f MB", elapsedMs, peakMB))
        print(String(format: "STASH-COMPAT no-op 5000 proxies + 50000 rules: %.1f ms", compatMs))
    }
}
