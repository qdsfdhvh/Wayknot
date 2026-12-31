import Foundation

// Run by tools/test_udp_hint.py, which adds `Store`: the production methods of ProxyStore.

var failures = 0
func check(_ ok: Bool, _ label: String) {
    print(ok ? "ok   \(label)" : "FAIL \(label)")
    if !ok { failures += 1 }
}
func hint(_ nodes: [(String, Int32?)]) -> Bool { UdpTimeoutHint.shows(for: nodes.map { .init(type: $0.0, latencyMs: $0.1) }) }

@main struct Main {
    @MainActor static func main() {
        check(hint([("Hysteria2", -1), ("Hysteria2", -1), ("Vless", 80)]), "all UDP nodes time out, TCP works")
        check(hint([("hysteria", -1), ("tuic", -1), ("ss", 80), ("vmess", -1)]), "types as in config files, mixed; one TCP node is enough")
        check(!hint([("Hysteria2", -1), ("Hysteria2", -1), ("Tuic", 90), ("Vless", 80)]), "one UDP node works")
        check(!hint([("Hysteria2", -1), ("Hysteria2", -1), ("WireGuard", 90), ("Vless", 80)]), "WireGuard works, so UDP does")
        check(!hint([("Hysteria2", -1), ("Hysteria2", -1), ("Hysteria2", -2), ("Vless", 80)]), "a node that failed did not time out")
        check(!hint([("Hysteria2", nil), ("Hysteria2", nil), ("Vless", nil)]), "nothing tested")
        check(!hint([]), "no nodes")
        check(!hint([("Hysteria2", -1), ("Hysteria2", nil), ("Vless", 80)]), "only one UDP node tested")
        check(hint([("Hysteria2", -1), ("Hysteria2", -1), ("Hysteria2", nil), ("Vless", 80)]), "untested nodes do not count")
        check(!hint([("Hysteria2", -1), ("Hysteria2", -1)]), "only UDP nodes")
        check(!hint([("Hysteria2", -1), ("Hysteria2", -1), ("Vless", -1), ("Trojan", -2)]), "TCP fails too")
        check(!hint([("Hysteria2", -1), ("Hysteria2", -1), ("Direct", 20), ("Tailscale", 30)]), "a direct connection is not a TCP node")
        check(!hint([("WireGuard", -1), ("WireGuard", -1), ("Vless", 80)]), "WireGuard alone: more likely a key")

        let hy = [ProxyNode(name: "hy1", type: "Hysteria2"), ProxyNode(name: "hy2", type: "Hysteria2")]
        let store = Store()
        store.groups = [
            ProxyGroup(name: "Main", type: "select", nodes: hy + [ProxyNode(name: "Auto", type: "url-test"), ProxyNode(name: "Same", type: "select")]),
            ProxyGroup(name: "Auto", type: "url-test", nodes: [ProxyNode(name: "v1", type: "Vless")], selectedNodeName: "v1"),
            ProxyGroup(name: "Same", type: "select", nodes: hy, selectedNodeName: "hy1"),
            ProxyGroup(name: "Other", type: "select", nodes: [ProxyNode(name: "v1", type: "Vless")]),
        ]
        func result(_ name: String, _ ms: Int32) { store.recordLatency(name: name, url: Store.url, value: ms); store.applyLatencies() }
        check(!store.showsUdpHint(for: "Main"), "store: before the first test")
        result("hy1", -1); result("v1", 80)
        check(!store.showsUdpHint(for: "Main"), "store: a node reached directly and through a group counts once")
        result("hy2", -1)
        check(store.showsUdpHint(for: "Main"), "store: shown, with the TCP node inside a nested group")
        check(!store.showsUdpHint(for: "Same") && !store.showsUdpHint(for: "Other"), "store: only in the group it is about")

        store.testingGroups = ["Main"]
        check(!store.showsUdpHint(for: "Main"), "store: hidden while testing")
        store.testingGroups = []
        store.clearLatencies(for: ["hy1", "hy2", "v1"].map { DelayTarget(proxyName: $0, testUrl: Store.url) }); store.applyLatencies()
        check(!store.showsUdpHint(for: "Main"), "store: a new test starts empty")
        result("hy1", 60); result("hy2", -1); result("v1", 80)
        check(!store.showsUdpHint(for: "Main"), "store: gone when a UDP node works")
        result("hy1", -1)
        check(store.showsUdpHint(for: "Main"), "store: back when it times out again")

        store.networkChanged()
        check(!store.showsUdpHint(for: "Main"), "store: gone on another network")
        check(store.latenciesByURL.count == 3, "store: the results themselves stay")
        result("hy1", -1); result("v1", 80)
        check(!store.showsUdpHint(for: "Main"), "store: results of the old network do not count")
        result("hy2", -1)
        check(store.showsUdpHint(for: "Main"), "store: shown again after a test on the new network")
        exit(failures == 0 ? 0 : 1)
    }
}
