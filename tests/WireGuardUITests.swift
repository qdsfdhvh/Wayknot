import Foundation

func require(_ condition: Bool, _ message: String = "") {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct WireGuardUITests {
    static func main() {
        // The camera sends the same code again and again.
        var gate = ScanGate()
        let link = "wg://198.51.100.1:51820?publickey=x"
        let outcomes = (0..<20).map { _ in gate.receive(link) }
        require(outcomes.filter { $0 != .ignore } == [.accept(link)], "one code is handled once: \(outcomes)")
        require(outcomes[0] == .accept(link), "at once")
        var unknown = ScanGate()
        let misses = (0..<20).map { _ in unknown.receive("just some text") }
        require(misses.filter { $0 == .unknown }.count == 1, "one hint, not one per frame")
        require(unknown.receive(link) == .accept(link), "a good code right after a bad one works")
        unknown = ScanGate()
        _ = unknown.receive("just some text")
        unknown.unknownHintEnded()
        require(unknown.receive("just some text") == .unknown, "the hint comes back")
        // 默认名称
        require(WireGuardUILogic.defaultName(suggestedName: "home", server: "vpn.example.com:51820") == "home",
                "suggested name wins")
        require(WireGuardUILogic.defaultName(suggestedName: "  ", server: "vpn.example.com:51820") == "vpn.example.com",
                "server host fallback")
        require(WireGuardUILogic.defaultName(suggestedName: "", server: "[2001:db8::1]:51820") == "2001:db8::1",
                "IPv6 host fallback")
        require(WireGuardUILogic.defaultName(suggestedName: "", server: "") == "WireGuard",
                "fallback when server empty")

        // 确认页默认值
        let split = WireGuardUILogic.defaults(
            suggestedName: "办公室", server: "vpn.example.com:51820",
            allowedIPs: ["10.9.0.0/24"], suggestedClaims: ["10.9.0.0/24"])
        require(split.name == "办公室" && split.claims == ["10.9.0.0/24"], "default name/claims")
        require(!split.offersRestRoute && !split.onlyIPv6Default, "split tunnel should not offer rest")

        let full = WireGuardUILogic.defaults(
            suggestedName: "", server: "router.example.com:51820",
            allowedIPs: ["0.0.0.0/0", "::/0"], suggestedClaims: ["10.9.0.0/24"])
        require(full.offersRestRoute && full.coversIPv4Default && full.coversIPv6Default, "dual default routes")
        require(!full.onlyIPv6Default, "dual stack is not IPv6-only")
        require(full.name == "router.example.com", "server fallback for full tunnel")

        let onlyV6 = WireGuardUILogic.defaults(
            suggestedName: "v6", server: "v6.example.com:51820",
            allowedIPs: ["::/0"], suggestedClaims: [])
        require(onlyV6.offersRestRoute && onlyV6.onlyIPv6Default && !onlyV6.coversIPv4Default,
                "IPv6-only default route")

        let onlyV4 = WireGuardUILogic.defaults(
            suggestedName: "v4", server: "v4.example.com:51820",
            allowedIPs: ["0.0.0.0/0"], suggestedClaims: [])
        require(onlyV4.offersRestRoute && !onlyV4.onlyIPv6Default, "IPv4-only default route")

        let none = WireGuardUILogic.defaults(
            suggestedName: "empty", server: "e.example.com:51820",
            allowedIPs: [], suggestedClaims: [])
        require(none.offersRestRoute && !none.onlyIPv6Default, "no AllowedIPs means default route")
        require(WireGuardUILogic.canTakeRest(allowedIPs: ["0.0.0.0/0"]), "canTakeRest default")
        require(!WireGuardUILogic.canTakeRest(allowedIPs: ["10.0.0.0/8"]), "split cannot take rest")

        // 重名建议
        var taken: Set<String> = []
        require(WireGuardUILogic.availableName(base: "办公室", isTaken: { taken.contains($0) }) == "办公室",
                "free name unchanged")
        taken = ["办公室"]
        require(WireGuardUILogic.availableName(base: "办公室", isTaken: { taken.contains($0) }) == "办公室 2",
                "first suggestion")
        taken = ["办公室", "办公室 2"]
        require(WireGuardUILogic.availableName(base: "办公室", isTaken: { taken.contains($0) }) == "办公室 3",
                "second suggestion")
        taken = ["办公室 2"]
        require(WireGuardUILogic.availableName(base: "办公室", isTaken: { taken.contains($0) }) == "办公室",
                "base stays when only numbered collisions")
        taken = ["WireGuard"]
        require(WireGuardUILogic.availableName(base: "  ", isTaken: { taken.contains($0) }) == "WireGuard 2",
                "empty base fallback suggestion")
        taken = ["家庭", "DIRECT"]
        let suggestion = WireGuardUILogic.availableName(base: "家庭", isTaken: { taken.contains($0) })
        require(suggestion == "家庭 2" && !taken.contains(suggestion), "suggestion avoids all taken names")
        let builtinSuggestion = WireGuardUILogic.availableName(base: "DIRECT", isTaken: { taken.contains($0) })
        require(builtinSuggestion == "DIRECT 2" && !taken.contains(builtinSuggestion),
                "builtin conflict suggestion")

        // 名称快照：一次解析后的 Set 查询、默认名被占用时自动换名、区分冲突来源
        let index = WireGuardNameIndex(
            local: ["家里"],
            group: ["PROXY"],
            subscription: ["订阅节点"],
            builtin: WireGuardNameIndex.builtinDefault)
        require(index.conflict(for: "家里") == .local, "local conflict")
        require(index.conflict(for: "PROXY") == .group, "group conflict")
        require(index.conflict(for: "订阅节点") == .subscription, "subscription conflict")
        require(index.conflict(for: "DIRECT") == .builtin, "builtin conflict")
        require(index.conflict(for: "  ") == .empty, "empty name conflict")
        require(index.conflict(for: "a,b") == .invalidChars, "comma conflict")
        require(index.conflict(for: "新节点") == nil, "free name")
        require(index.availableName(base: "家里", fallback: "WireGuard") == "家里 2",
                "occupied default auto-renamed")
        require(index.availableName(base: "PROXY", fallback: "WireGuard") == "PROXY 2",
                "occupied group auto-renamed")
        require(index.availableName(base: "新节点", fallback: "WireGuard") == "新节点",
                "free default unchanged")
        var numbered = WireGuardNameIndex(local: ["办公室", "办公室 2"])
        require(numbered.availableName(base: "办公室") == "办公室 3",
                "auto rename skips multiple occupied names")

        // 扫码结果分派
        let fakePrivate = String(repeating: "A", count: 43) + "="
        let fakePublic = String(repeating: "B", count: 43) + "="
        let config = """
        [Interface]
        PrivateKey = \(fakePrivate)
        Address = 10.9.0.2/32
        [Peer]
        PublicKey = \(fakePublic)
        Endpoint = router.example.com:51820
        AllowedIPs = 0.0.0.0/0
        """
        require(WireGuardUILogic.scanTarget(config) == .wireGuardConfig, "config text")
        require(WireGuardUILogic.scanTarget("  " + config + "\n") == .wireGuardConfig, "trimmed config")
        require(WireGuardUILogic.scanTarget("wireguard://AAAA") == .wireGuardLink, "wireguard scheme")
        require(WireGuardUILogic.scanTarget("WG://AAAA") == .wireGuardLink, "wg scheme case-insensitive")
        require(WireGuardUILogic.scanTarget("https://example.com/router.conf") == .wireGuardLink, ".conf URL")
        require(WireGuardUILogic.scanTarget("https://example.com/sub?token=1") == .subscription, "subscription URL")
        require(WireGuardUILogic.scanTarget("ss://abc@example.com:8388") == .nodeLink, "node link")
        require(WireGuardUILogic.scanTarget("vless://abc@example.com:443") == .nodeLink, "vless link")
        require(WireGuardUILogic.scanTarget("hello world") == .unknown, "unknown text")
        require(WireGuardUILogic.scanTarget("   ") == .unknown, "empty")

        // 走这里的流量：不可用节点不承接、关闭/未连接不写正在走、其余流量状态
        let home = WireGuardUILogic.TrafficSource(name: "家里", claims: ["10.8.0.0/24"], isUnavailable: false)
        let office = WireGuardUILogic.TrafficSource(name: "公司", claims: ["10.20.0.0/16"], isUnavailable: true)
        let unavailableOnly = WireGuardUILogic.trafficSummary(
            isEnabled: true, isLive: true, sources: [home, office], restGoesToWireGuard: false)
        require(unavailableOnly.claims == ["10.8.0.0/24"], "unavailable node claims excluded")
        require(!unavailableOnly.takesRest, "rest not selected")
        require(unavailableOnly.inactiveReason == nil, "active when available claims exist")

        let multi = WireGuardUILogic.trafficSummary(
            isEnabled: true, isLive: true,
            sources: [home,
                      WireGuardUILogic.TrafficSource(name: "公司", claims: ["10.8.0.0/24", "10.20.0.0/16"], isUnavailable: false)],
            restGoesToWireGuard: true)
        require(multi.claims == ["10.8.0.0/24", "10.20.0.0/16"], "claims deduped in order")
        require(multi.takesRest, "rest chip only when rest goes to wireguard")
        require(multi.inactiveReason == nil, "rest-only node still active")

        let onlyRest = WireGuardUILogic.trafficSummary(
            isEnabled: true, isLive: true,
            sources: [WireGuardUILogic.TrafficSource(name: "家", claims: [], isUnavailable: false)],
            restGoesToWireGuard: true)
        require(onlyRest.claims.isEmpty && onlyRest.takesRest && onlyRest.inactiveReason == nil,
                "rest-only connection is active")

        let disabled = WireGuardUILogic.trafficSummary(
            isEnabled: false, isLive: false, sources: [home], restGoesToWireGuard: true)
        require(disabled.claims.isEmpty && !disabled.takesRest && disabled.inactiveReason == .disabled,
                "disabled hides claims and rest")

        let disconnected = WireGuardUILogic.trafficSummary(
            isEnabled: true, isLive: false, sources: [home], restGoesToWireGuard: true)
        require(disconnected.claims.isEmpty && !disconnected.takesRest && disconnected.inactiveReason == .notConnected,
                "not connected hides claims and rest")

        let noClaims = WireGuardUILogic.trafficSummary(
            isEnabled: true, isLive: true, sources: [office], restGoesToWireGuard: false)
        require(noClaims.claims.isEmpty && !noClaims.takesRest && noClaims.inactiveReason == .noActiveClaims,
                "only unavailable nodes means no active claims")

        print("PASS: wg ui logic")
    }
}
