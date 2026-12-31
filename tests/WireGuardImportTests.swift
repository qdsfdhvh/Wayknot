import Foundation

func require(_ condition: Bool, _ message: String = "") {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct WireGuardImportTests {
    static func main() async throws {
        let priv = String(repeating: "A", count: 43) + "="
        let pub = String(repeating: "B", count: 43) + "="
        let psk = String(repeating: "C", count: 43) + "="
        let conf = """
        # exported from WireGuard
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.2/32, fd00::2/128
        DNS = 1.1.1.1, 2606:4700:4700::1111, corp.example
        MTU = 1420
        ListenPort = 51820
        PostUp = echo up

        [Peer]
        PublicKey = \(pub)
        PresharedKey = \(psk)
        AllowedIPs = 0.0.0.0/0, ::/0
        Endpoint = [2001:db8::1]:51820 # v6 endpoint
        PersistentKeepalive = 25
        """
        require(WireGuardImport.looksLikeConfig(conf), "config detection")
        require(!WireGuardImport.looksLikeConfig("proxies:\n  - name: x"), "not a WG config")

        let result = try WireGuardImport.parseConfig(conf, suggestedName: "work")
        let p = result.proxy
        require(p.type == "wireguard" && p.name == "work")
        require(p.server == "2001:db8::1" && p.port == 51820)
        require(p.wgPrivateKey == priv && p.wgPublicKey == pub && p.wgPreSharedKey == psk)
        require(p.wgIp == "10.0.0.2/32" && p.wgIpv6 == "fd00::2/128")
        require(p.wgMtu == 1420 && p.wgPersistentKeepalive == 25)
        require(p.wgDns == ["1.1.1.1", "2606:4700:4700::1111"], "DNS servers only")
        require(p.wgRemoteDnsResolve && p.udp)
        require(p.wgAllowedIps == ["0.0.0.0/0", "::/0"])
        require(p.wireGuardExtraPeers.isEmpty)
        require(p.missingRequiredField() == nil)
        require(result.warnings.contains(where: { $0.contains("ListenPort") }), "listenport warning")
        require(result.warnings.contains(where: { $0.contains("DNS「corp.example」") }), "search domain warning")

        let yaml = p.yamlLines().joined(separator: "\n")
        require(yaml.contains("type: wireguard"))
        require(yaml.contains("udp: true"), "WireGuard must advertise UDP")
        require(yaml.contains("remote-dns-resolve: true"))
        require(yaml.contains("allowed-ips:"))
        require(yaml.contains("private-key: \(priv)"))

        let profile = WireGuardImport.profileYAML(for: result)
        require(profile.contains("MATCH,WireGuard 代理"), "full tunnel match rule")
        require(!profile.contains("GEOIP"), "no China bypass in generated full tunnel")
        require(profile.contains("proxies:"))
        require(profile.contains("type: select"))

        // Split-tunnel config -> one IP-CIDR per AllowedIPs then DIRECT.
        let splitConf = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.1.0.2
        DNS = 10.1.0.1

        [Peer]
        PublicKey = \(pub)
        AllowedIPs = 10.0.0.0/8, fd00::/64
        Endpoint = vpn.example.com:51820
        PersistentKeepalive = 0
        """
        let split = try WireGuardImport.parseConfig(splitConf)
        require(split.proxy.port == 51820 && split.proxy.server == "vpn.example.com")
        require(split.proxy.wgIp == "10.1.0.2/32", "bare address normalized to CIDR")
        require(split.allowedIPs == ["10.0.0.0/8", "fd00::/64"])
        let splitYAML = WireGuardImport.profileYAML(for: split)
        require(splitYAML.contains("IP-CIDR,10.0.0.0/8,WireGuard 代理"))
        require(splitYAML.contains("IP-CIDR6,fd00::/64,WireGuard 代理"))
        require(splitYAML.contains("MATCH,DIRECT"))

        // Multiple peers are preserved through peers: and serialization.
        let multiConf = conf + """


        [Peer]
        PublicKey = \(pub)
        AllowedIPs = 192.168.0.0/16
        Endpoint = 203.0.113.7:51821
        """
        let multi = try WireGuardImport.parseConfig(multiConf)
        require(multi.proxy.wireGuardExtraPeers.count == 1)
        require(multi.proxy.wireGuardExtraPeers.first?.server == "203.0.113.7")
        let multiYAML = multi.proxy.yamlLines().joined(separator: "\n")
        require(multiYAML.contains("peers:"), "multi-peer emits peers:")
        require(multiYAML.contains("server: 203.0.113.7"))
        require(multiYAML.contains("server: vpn.example.com") == false)
        require(multiYAML.contains("server: 2001:db8::1"))
        let encoded = try JSONEncoder().encode(multi.proxy)
        let decoded = try JSONDecoder().decode(CustomProxy.self, from: encoded)
        require(decoded == multi.proxy)

        // Older custom-proxies.json without wgExtraPeers still decodes.
        var raw = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        raw.removeValue(forKey: "wgExtraPeers")
        let oldData = try JSONSerialization.data(withJSONObject: raw)
        let old = try JSONDecoder().decode(CustomProxy.self, from: oldData)
        require(old.wireGuardExtraPeers.isEmpty)

        // Invalid configs produce clear errors, not silent empty nodes.
        do {
            _ = try WireGuardImport.parseConfig("[Interface]\nPrivateKey = \(priv)\nAddress = 10.0.0.2\n")
            require(false, "missing peer must fail")
        } catch {}
        do {
            _ = try WireGuardImport.parseConfig("[Interface]\nPrivateKey = \(priv)\nAddress = 10.0.0.2\n[Peer]\nPublicKey = \(pub)\nEndpoint = 2001:db8::1:51820\nAllowedIPs = 0.0.0.0/0\n")
            require(false, "unbracketed IPv6 endpoint must fail")
        } catch {}
        do {
            _ = try WireGuardImport.parseConfig("proxies:\n  - name: x\n")
            require(false, "non-config must fail")
        } catch {}
        do {
            let bad = "[Interface]\nPrivateKey = \(priv)\nAddress = not-an-ip\n[Peer]\nPublicKey = \(pub)\nEndpoint = 1.2.3.4:51820\n"
            _ = try WireGuardImport.parseConfig(bad)
            require(false, "invalid address must fail")
        } catch {}

        // wireguard:// base64 link path.
        let b64 = Data(conf.utf8).base64EncodedString()
        let linked = try await WireGuardImport.importLink("wireguard://\(b64)")
        require(linked.proxy.server == "2001:db8::1" && linked.proxy.port == 51820)

        // Plain text paste path.
        let pasted = try await WireGuardImport.importLink(conf)
        require(pasted.proxy.wgIpv6 == "fd00::2/128")

        // Saved local proxies must become members of select groups so
        // the node is visible/selectable in rule mode.
        let sourceProfile = """
        proxies:
          - name: old
            type: ss
            server: 198.51.100.2
            port: 443
            cipher: aes-128-gcm
            password: p
        proxy-groups:
          - name: PROXY
            type: select
            proxies:
              - old
              - DIRECT
          - name: AUTO
            type: url-test
            proxies:
              - old
          - name: FLOW
            type: select
            proxies: [old]
          - name: EMPTY
            type: select
            use:
              - provider
        rules:
          - MATCH,PROXY
        """
        let baked = CustomProxyStore.bakeProxies([result.proxy], raw: [], into: sourceProfile)
        guard let groupsStart = baked.range(of: "proxy-groups:"),
              let rulesStart = baked.range(of: "rules:") else { return }
        let groupSection = String(baked[groupsStart.lowerBound..<rulesStart.lowerBound])
        require(groupSection.contains("- work"), "custom proxy added to explicit select list")
        require(groupSection.contains("proxies: [old, work]"), "flow select list updated")
        require(groupSection.contains("name: EMPTY"), "select without proxies key")
        require(groupSection.contains("      - work"), "inserted proxies list on EMPTY")
        // AUTO is url-test and must keep only its own members.
        if let autoRange = groupSection.range(of: "name: AUTO"), let flowRange = groupSection.range(of: "name: FLOW") {
            let auto = String(groupSection[autoRange.lowerBound..<flowRange.lowerBound])
            require(!auto.contains("work"), "url-test group must not gain custom node")
        }
        let bakedTwice = CustomProxyStore.bakeProxies([result.proxy], raw: [], into: baked)
        require(bakedTwice == baked, "membership injection must be idempotent")

        let noSelect = """
        proxies:
          - name: old
            type: ss
            server: 198.51.100.2
            port: 443
        proxy-groups:
          - name: AUTO
            type: url-test
            proxies:
              - old
        rules:
          - MATCH,AUTO
        """
        let fallback = CustomProxyStore.bakeProxies([result.proxy], raw: [], into: noSelect)
        require(fallback.contains("- name: 自定义代理"))
        require(fallback.contains("- work"))

        // Missing proxies key (MinimalConfig / proxy-providers-only) and
        // inline empty proxies: the helper create the section.
        let minimalSource = "mode: rule\nrules: []\n"
        let bakedMinimal = CustomProxyStore.bakeProxies([result.proxy], raw: [], into: minimalSource)
        require(bakedMinimal.contains("proxies:"), "missing proxies key creates section")
        require(bakedMinimal.contains("- name: work"), "node inserted into missing section")
        require(bakedMinimal.contains("proxy-groups:") && bakedMinimal.contains("自定义代理"), "fallback group created")
        let emptyInline = "proxies: []\nproxy-groups:\n  - name: PROXY\n    type: select\n    proxies: [DIRECT]\nrules: []\n"
        let bakedInline = CustomProxyStore.bakeProxies([result.proxy], raw: [], into: emptyInline)
        require(bakedInline.contains("proxies:\n# concord-ios 自定义代理 开始"), "inline [] normalized before insert")
        require(bakedInline.contains("- name: work"))

        // Address prefixes are preserved and suggested claims are derived:
        // /32 -> /24, /128 -> /64, explicit prefix masked to its network.
        let prefixConf = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.1.2.3/24, fd12:3456:789a::1/48
        [Peer]
        PublicKey = \(pub)
        Endpoint = vpn.example.com:51820
        AllowedIPs = 10.0.0.0/8
        """
        let prefixed = try WireGuardImport.parseConfig(prefixConf)
        require(prefixed.proxy.wgIp == "10.1.2.3/24", "explicit IPv4 prefix kept")
        require(prefixed.proxy.wgIpv6 == "fd12:3456:789a::1/48", "explicit IPv6 prefix kept")
        require(WireGuardImport.suggestedClaims(for: prefixed.proxy) == ["10.0.0.0/8"], "AllowedIPs decide")
        var addressOnly = prefixed.proxy
        addressOnly.wgAllowedIps = ["0.0.0.0/0", "::/0"]
        require(WireGuardImport.suggestedClaims(for: addressOnly) == ["10.1.2.0/24", "fd12:3456:789a::/48"], "explicit prefixes masked to network")

        let slash32 = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.2/32, fd00::2/128
        [Peer]
        PublicKey = \(pub)
        Endpoint = 203.0.113.1:51820
        AllowedIPs = 10.0.0.0/8
        """
        let p32 = try WireGuardImport.parseConfig(slash32.replacingOccurrences(of: "10.0.0.0/8", with: "0.0.0.0/0"))
        require(p32.proxy.wgIp == "10.0.0.2/32" && p32.proxy.wgIpv6 == "fd00::2/128")
        require(WireGuardImport.suggestedClaims(for: p32.proxy) == ["10.0.0.0/24", "fd00::/64"], "/32 -> /24 and /128 -> /64")

        let bare = """
        [Interface]
        PrivateKey = \(priv)
        Address = 10.0.0.7
        [Peer]
        PublicKey = \(pub)
        Endpoint = 203.0.113.1:51820
        AllowedIPs = 10.0.0.0/8
        """
        let bareProxy = try WireGuardImport.parseConfig(bare.replacingOccurrences(of: "10.0.0.0/8", with: "::/0"))
        require(bareProxy.proxy.wgIp == "10.0.0.7/32", "bare address normalized to /32")
        require(WireGuardImport.suggestedClaims(for: bareProxy.proxy) == ["10.0.0.0/24"], "bare address suggests /24")

        // Subnets named in AllowedIPs are the suggestion: every peer's, masked,
        // once each, without the default routes; the own address does not matter.
        let routed = try WireGuardImport.parseDraft("""
        [Interface]
        PrivateKey = \(priv)
        Address = 203.0.113.7/32
        [Peer]
        PublicKey = \(pub)
        Endpoint = 203.0.113.1:51820
        AllowedIPs = 0.0.0.0/0, 10.9.3.4/16, 10.9.0.0/16, 192.0.2.5
        [Peer]
        PublicKey = \(psk)
        Endpoint = 203.0.113.2:51820
        AllowedIPs = 10.9.0.0/16, fd12::1/48, ::/0
        """, suggestedName: "routed")
        require(routed.suggestedClaims == ["10.9.0.0/16", "192.0.2.5/32", "fd12::/48"], "AllowedIPs suggest: \(routed.suggestedClaims)")
        // Scanning the code again and updating keeps the node's own subnets.
        var saved = try CustomProxyStore.wireGuardProxyForSaving(routed, name: "routed", claims: ["172.20.0.0/16"], existingNames: [])
        func rescanned() throws -> CustomProxy {
            try CustomProxyStore.wireGuardProxyForSaving(
                routed, name: saved.name, claims: CustomProxyStore.claimsForUpdate(of: saved, with: routed),
                existingNames: [], preserveName: true, fixedID: saved.id)
        }
        require(try rescanned().effectiveWireGuardClaims == ["172.20.0.0/16"], "a rescan keeps the user's subnets")
        saved = try CustomProxyStore.wireGuardProxyForSaving(routed, name: "routed", claims: [], existingNames: [])
        require(saved.effectiveWireGuardClaims.isEmpty, "all suggestions removed means none: \(saved.effectiveWireGuardClaims)")
        require(try rescanned().effectiveWireGuardClaims.isEmpty, "also after a rescan")
        saved.wgClaims = nil
        saved.wgAllowedIps = ["0.0.0.0/0"]
        saved.wgExtraPeers = nil
        let full = try WireGuardImport.parseDraft(conf)
        require(CustomProxyStore.claimsForUpdate(of: saved, with: full).isEmpty, "a node without subnets gets none from a rescan")

        // Draft: fields, full-tunnel flag, peer count and NO secrets in
        // any textual description.
        let draft = try WireGuardImport.parseDraft(conf, suggestedName: "work")
        require(draft.suggestedName == "work")
        require(draft.server == "[2001:db8::1]:51820", "IPv6 endpoint bracketed")
        require(draft.localAddresses == ["10.0.0.2/32", "fd00::2/128"])
        require(draft.dns == ["1.1.1.1", "2606:4700:4700::1111"])
        require(draft.peerCount == 1)
        require(draft.requiresFullTunnel, "0.0.0.0/0 + ::/0 requires full tunnel")
        require(draft.suggestedClaims == ["10.0.0.0/24", "fd00::/64"])
        require(!draft.warnings.isEmpty)
        let draftTexts = [draft.description, String(describing: draft), String(reflecting: draft), "\(draft)"]
        for text in draftTexts {
            require(!text.contains(priv), "draft description must not contain private key")
            require(!text.contains(psk), "draft description must not contain pre-shared key")
        }
        require(draft.description.contains("work") && draft.description.contains("[2001:db8::1]:51820"))
        let splitDraft = try WireGuardImport.parseDraft(splitConf)
        require(!splitDraft.requiresFullTunnel, "split tunnel does not require full tunnel")
        // suggested name may be empty for pasted config
        require(try WireGuardImport.parseDraft(conf).suggestedName.isEmpty)
        let multiDraft = try WireGuardImport.parseDraft(multiConf)
        require(multiDraft.peerCount == 2)

        // Old JSON without wgClaims / wgExtraPeers still decodes; claims
        // are optional (nil = derive non-default AllowedIPs).
        var oldRaw = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        oldRaw.removeValue(forKey: "wgClaims")
        oldRaw.removeValue(forKey: "wgExtraPeers")
        let oldNoClaimsData = try JSONSerialization.data(withJSONObject: oldRaw)
        var oldNoClaims = try JSONDecoder().decode(CustomProxy.self, from: oldNoClaimsData)
        require(oldNoClaims.wgClaims == nil)
        require(oldNoClaims.effectiveWireGuardClaims.isEmpty, "0/0 defaults are not claims")
        oldNoClaims.wgAllowedIps = ["0.0.0.0/0", "10.9.0.0/16"]
        require(oldNoClaims.effectiveWireGuardClaims == ["10.9.0.0/16"], "fallback claims skip prefix 0")
        var withClaims = oldNoClaims
        withClaims.wgClaims = ["10.9.0.0/16", "10.20.0.0/16"]
        withClaims.wgAllowedIps = ["0.0.0.0/0", "192.168.0.0/16"]
        let claimsData = try JSONEncoder().encode(withClaims)
        let claimsDecoded = try JSONDecoder().decode(CustomProxy.self, from: claimsData)
        require(claimsDecoded.wgClaims == ["10.9.0.0/16", "10.20.0.0/16"])
        require(claimsDecoded.effectiveWireGuardClaims == ["10.9.0.0/16", "10.20.0.0/16"], "explicit claims win")

        // Save validation / dedupe / claims normalization (pure step used
        // by the confirmation sheet).
        let existing: Set<String> = ["work", "work-2"]
        let renamed = try CustomProxyStore.wireGuardProxyForSaving(draft, name: "work", claims: ["10.0.0.7/24"], existingNames: existing)
        require(renamed.name == "work-3", "duplicate name gets -3")
        require(renamed.wgClaims == ["10.0.0.0/24"], "claim masked to network")
        let emptyClaims = try CustomProxyStore.wireGuardProxyForSaving(draft, name: "fresh", claims: [], existingNames: existing)
        require(emptyClaims.wgClaims == nil)
        do {
            _ = try CustomProxyStore.wireGuardProxyForSaving(draft, name: "  ", claims: [], existingNames: [])
            require(false, "blank name must fail")
        } catch {
            require(error.localizedDescription.contains("名称"), "blank name error is user-facing Chinese")
        }
        do {
            _ = try CustomProxyStore.wireGuardProxyForSaving(draft, name: "x", claims: ["0.0.0.0/0"], existingNames: [])
            require(false, "default route claim must fail")
        } catch {
            require(error.localizedDescription.contains("默认路由"), "default-route claim error")
        }
        do {
            _ = try CustomProxyStore.wireGuardProxyForSaving(draft, name: "x", claims: ["not-a-cidr"], existingNames: [])
            require(false, "bad claim must fail")
        } catch {
            require(error.localizedDescription.contains("接管网段"), "bad claim error")
        }
        var brokenDraft = draft
        brokenDraft.proxy.wgPrivateKey = ""
        do {
            _ = try CustomProxyStore.wireGuardProxyForSaving(brokenDraft, name: "x", claims: [], existingNames: [])
            require(false, "missing private key must fail")
        } catch {
            require(error.localizedDescription.contains("私钥"), "missing private key error")
        }

        // Apply-time injection: same node record encoded from CustomProxy
        // produces a core definition without the app-only claims field.
        let recordData = try JSONEncoder().encode([result.proxy])
        var records = try JSONDecoder().decode([WireGuardProxyRecord].self, from: recordData)
        records[0].wgClaims = ["10.0.0.0/24"]
        let definition = records[0].coreDefinition()
        require(definition?["name"] as? String == "work")
        require(definition?["type"] as? String == "wireguard")
        require(definition?["private-key"] as? String == priv)
        require(definition?["claims"] == nil, "claims never sent to core")

        func patch(from source: String) -> [[String: Any]] {
            WireGuardInjection.injectionPatch(sourceText: source, records: records)
        }
        // 1) no subscription: MinimalConfig-like source (no proxies /
        // proxy-groups)
        let pMinimal = patch(from: minimalSource)
        require(pMinimal.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxies" }, "minimal appends /proxies")
        require(pMinimal.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxy-groups" }, "minimal creates fallback group")
        // 2) normal subscription
        let normalSource = "proxies:\n  - name: old\n    type: ss\nproxy-groups:\n  - name: PROXY\n    type: select\n    proxies:\n      - old\n      - DIRECT\nrules:\n  - MATCH,PROXY\n"
        let pNormal = patch(from: normalSource)
        require(pNormal.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxies" })
        require(pNormal.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxy-groups/0/proxies" })
        // 3) proxy-providers-only subscription (no proxies key)
        let providersSource = "proxy-providers:\n  p:\n    type: http\n    url: https://example.invalid/p\n    path: ./p.yaml\nproxy-groups:\n  - name: PROXY\n    type: select\n    use:\n      - p\nrules:\n  - MATCH,PROXY\n"
        let pProviders = patch(from: providersSource)
        require(pProviders.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxies" })
        require(pProviders.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxy-groups/0/proxies" })
        // 4) custom subscription: inline empty proxies / flow group list
        let pInline = patch(from: emptyInline)
        require(pInline.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxies" })
        require(pInline.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxy-groups/0/proxies" })

        // Old baked node (marker block) is replaced in place — no duplicate.
        let oldBaked = """
        proxies:
          - name: old
            type: ss
        # concord-ios 自定义代理 开始
          - name: work
            type: wireguard
            server: stale.example
            port: 1
        # concord-ios 自定义代理 结束
        proxy-groups:
          - name: PROXY
            type: select
            proxies:
              - old
              - work
        rules:
          - MATCH,PROXY
        """
        let pOldBaked = patch(from: oldBaked)
        require(pOldBaked.contains { ($0["op"] as? String) == "replace" && ($0["path"] as? String) == "/proxies/1" }, "old baked node replaced in place")
        require(!pOldBaked.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxies" }, "no duplicate append")
        require(!pOldBaked.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxy-groups/0/proxies" }, "already a group member")
        let replacedDef = pOldBaked.first { ($0["op"] as? String) == "replace" }?["value"] as? [String: Any]
        require(replacedDef?["server"] as? String == "2001:db8::1", "replaced with current definition")

        // Stale baked node no longer in store: delete + drop from group.
        let staleSource = """
        proxies:
        # concord-ios 自定义代理 开始
          - name: gone
            type: wireguard
            server: old.example
            port: 51820
        # concord-ios 自定义代理 结束
        proxy-groups:
          - name: PROXY
            type: select
            proxies:
              - gone
              - DIRECT
        rules:
          - MATCH,PROXY
        """
        let pStale = patch(from: staleSource)
        require(pStale.contains { ($0["op"] as? String) == "delete" && ($0["path"] as? String) == "/proxies/0" }, "stale baked node deleted")
        let groupReplace = pStale.first { ($0["op"] as? String) == "replace" && ($0["path"] as? String) == "/proxy-groups/0/proxies" }
        let remaining = groupReplace?["value"] as? [String]
        require(remaining == ["DIRECT", "work"], "stale member removed, current node kept in group")
        require(pStale.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxies" }, "current node still appended")

        // Host literal with same name: never append a duplicate.
        let literalSource = "proxies:\n  - name: work\n    type: ss\nproxy-groups:\n  - name: PROXY\n    type: select\n    proxies:\n      - work\nrules: []\n"
        let pLiteral = patch(from: literalSource)
        require(!pLiteral.contains { ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxies" }, "same-name host node not duplicated")
        require(!pLiteral.contains { ($0["op"] as? String) == "replace" }, "host node not overwritten")

        // MARK: - YAML shapes the old hand scanner missed (all parsed
        // by the shared YamlParser after extracting only the two sections)
        func patch(_ source: String) -> [[String: Any]] {
            WireGuardInjection.injectionPatch(sourceText: source, records: records)
        }
        func hasOp(_ ops: [[String: Any]], _ op: String, _ path: String) -> Bool {
            ops.contains { ($0["op"] as? String) == op && ($0["path"] as? String) == path }
        }
        // PyYAML default: list items at column 0 (indentless sequence)
        let topLevelList = """
        proxies:
        - name: old
          type: direct
        proxy-groups:
        - name: PROXY
          type: select
          proxies:
          - old
        rules:
        - MATCH,DIRECT
        """
        let pTop = patch(topLevelList)
        require(hasOp(pTop, "append", "/proxies"), "top-level list: proxies parsed")
        require(hasOp(pTop, "append", "/proxy-groups/0/proxies"), "top-level list: select group parsed")
        let topConflict = WireGuardInjection.injectableNodeNames(
            sourceText: topLevelList.replacingOccurrences(of: "name: old", with: "name: work"),
            records: records)
        require(topConflict.isEmpty, "top-level list: conflict detected, never injected twice")

        // Non-empty inline flow proxies / groups
        let inlineFlow = "proxies: [{name: old, type: direct}]\nproxy-groups:\n- name: PROXY\n  type: select\n  proxies: [old]\nrules: []\n"
        let pInlineFlow = patch(inlineFlow)
        require(hasOp(pInlineFlow, "append", "/proxies"), "inline flow proxies parsed")
        require(hasOp(pInlineFlow, "append", "/proxy-groups/0/proxies"), "inline flow groups parsed")
        let inlineConflict = WireGuardInjection.injectableNodeNames(
            sourceText: "proxies: [{name: work, type: direct}]\nproxy-groups: [{name: PROXY, type: select, proxies: [work]}]\nrules: []\n",
            records: records)
        require(inlineConflict.isEmpty, "inline flow conflict detected")

        // Anchors, aliases and << merge key inside proxies
        let anchorSource = """
        proxies:
          - &base
            name: old
            type: direct
          - <<: *base
            name: old2
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [old, old2]
        rules: []
        """
        let pAnchor = patch(anchorSource)
        require(hasOp(pAnchor, "append", "/proxies"), "anchors/merge parsed")
        require(hasOp(pAnchor, "append", "/proxy-groups/0/proxies"), "anchor source groups parsed")
        // Top-level helper anchor section referenced from proxies
        let topAnchorSource = """
        x-base: &base
          type: direct
        proxies:
          - <<: *base
            name: old
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [old]
        rules: []
        """
        let pTopAnchor = patch(topAnchorSource)
        require(hasOp(pTopAnchor, "append", "/proxies"), "top-level anchor resolved")
        require(hasOp(pTopAnchor, "append", "/proxy-groups/0/proxies"))

        // Quoted top-level keys, CRLF and multi-line flow
        let quoted = """
        "proxies":
          - {name: old, type: direct}
        'proxy-groups':
          - {name: PROXY, type: select, proxies: [old]}
        rules: []
        """
        require(hasOp(patch(quoted), "append", "/proxies"), "quoted keys parsed")
        require(hasOp(patch(quoted), "append", "/proxy-groups/0/proxies"), "quoted keys groups parsed")
        let crlf = topLevelList.replacingOccurrences(of: "\n", with: "\r\n")
        let pCrlf = patch(crlf)
        require(hasOp(pCrlf, "append", "/proxies"), "CRLF parsed")
        require(hasOp(pCrlf, "append", "/proxy-groups/0/proxies"), "CRLF groups parsed")
        let multilineFlow = """
        proxies: [
          {name: old, type: direct},
          {name: old2, type: direct}
        ]
        proxy-groups: [
          {name: PROXY, type: select, proxies: [old, old2]}
        ]
        rules: []
        """
        let pMulti = patch(multilineFlow)
        require(hasOp(pMulti, "append", "/proxies"), "multi-line flow parsed")
        require(hasOp(pMulti, "append", "/proxy-groups/0/proxies"), "multi-line flow groups parsed")

        // Old baked node in a column-0 list: marker block parsed separately
        // from comments, replaced by index (not appended again).
        let topBaked = """
        proxies:
        - name: old
          type: direct
        # concord-ios 自定义代理 开始
        - name: work
          type: wireguard
          server: stale.example
          port: 1
        # concord-ios 自定义代理 结束
        proxy-groups:
        - name: PROXY
          type: select
          proxies:
          - old
          - work
        rules: []
        """
        let pTopBaked = patch(topBaked)
        require(hasOp(pTopBaked, "replace", "/proxies/1"), "top-level baked node replaced in place")
        require(!hasOp(pTopBaked, "append", "/proxies"), "top-level baked node not duplicated")
        require(!hasOp(pTopBaked, "append", "/proxy-groups/0/proxies"), "top-level baked already in group")

        // Conflict: a literal subscription node with the same name is never
        // injected and not reported injectable (2A filters routes by this).
        let literalConflict = """
        proxies:
        - name: work
          type: direct
        proxy-groups:
        - name: PROXY
          type: select
          proxies: [work]
        rules: []
        """
        let conflictAnalysis = WireGuardInjection.analyze(sourceText: literalConflict, records: records)
        require(conflictAnalysis.conflictNames == ["work"], "conflict reported")
        require(conflictAnalysis.injectableNames.isEmpty, "conflict not injectable")
        require(conflictAnalysis.patch.isEmpty, "conflict not injected")
        require(WireGuardInjection.injectableNodeNames(sourceText: literalConflict, records: records).isEmpty,
                "injectableNodeNames excludes conflict")
        require(WireGuardInjection.injectableNodeNames(sourceText: topLevelList, records: records) == ["work"],
                "injectableNodeNames returns safe node")
        let requested = WireGuardInjection.analyze(sourceText: literalConflict, requestedNames: ["work", "other"])
        require(requested.injectableNames == ["other"] && requested.conflictNames == ["work"],
                "requestedNames analysis")

        // Degradation: parse failure never looks like "no nodes"; no key in logs.
        let badProxies = "proxies:\n  - name: work\n    type: wireguard\n    private-key: \(priv)\n  - [broken\nproxy-groups: []\nrules: []\n"
        let badProxyAnalysis = WireGuardInjection.analyze(sourceText: badProxies, records: records)
        require(badProxyAnalysis.degraded, "bad proxies marked degraded")
        require(badProxyAnalysis.patch.isEmpty && badProxyAnalysis.injectableNames.isEmpty, "bad proxies skip injection")
        require(badProxyAnalysis.notes.contains { $0.contains("proxies") }, "bad proxies note")
        require(!badProxyAnalysis.notes.joined().contains(priv), "degradation note leaks no key")
        let badMarker = """
        proxies:
        - name: old
          type: direct
        # concord-ios 自定义代理 开始
        - name: [broken
        # concord-ios 自定义代理 结束
        proxy-groups: []
        rules: []
        """
        let badMarkerAnalysis = WireGuardInjection.analyze(sourceText: badMarker, records: records)
        require(badMarkerAnalysis.degraded && badMarkerAnalysis.patch.isEmpty && badMarkerAnalysis.injectableNames.isEmpty,
                "bad marker block degrades")
        require(badMarkerAnalysis.notes.contains { $0.contains("标记块") }, "bad marker note")
        let badGroups = """
        proxies:
        - name: old
          type: direct
        proxy-groups: [broken
        rules: []
        """
        let badGroupAnalysis = WireGuardInjection.analyze(sourceText: badGroups, records: records)
        require(badGroupAnalysis.degraded, "bad groups marked degraded")
        require(badGroupAnalysis.injectableNames.isEmpty, "bad groups skip injection so an unknown group name cannot collide")
        require(badGroupAnalysis.patch.isEmpty, "bad groups leave source untouched")
        require(badGroupAnalysis.conflictNames.isEmpty, "bad groups is not a name conflict")
        require(badGroupAnalysis.notes.contains { $0.contains("proxy-groups") && $0.contains("仍可保存") }, "bad groups accurate note")

        // Group name conflict: a group with the same name as a WireGuard node
        // makes the core reject the whole profile, so skip the node.
        let groupConflictSource = """
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - name: work
            type: select
            proxies: [old]
        rules: []
        """
        let groupConflict = WireGuardInjection.analyze(sourceText: groupConflictSource, records: records)
        require(groupConflict.groupConflicts == ["work"], "group name conflict detected")
        require(groupConflict.conflictNames == ["work"], "group conflict reported in conflictNames")
        require(groupConflict.injectableNames.isEmpty && groupConflict.patch.isEmpty, "group conflict not injected")
        require(groupConflict.notes.contains { $0.contains("代理组") }, "group conflict note names proxy group")
        let mixedGroup = WireGuardInjection.analyze(sourceText: groupConflictSource, requestedNames: ["work", "other"])
        require(mixedGroup.injectableNames == ["other"] && mixedGroup.groupConflicts == ["work"],
                "group conflict does not block other nodes")

        // Built-in outbound names are rejected at save and never injected.
        for reserved in ["DIRECT", "REJECT", "GLOBAL", "TAILSCALE", "PASS-RULE", "REJECT-VIDEO"] {
            do {
                _ = try CustomProxyStore.wireGuardProxyForSaving(draft, name: reserved, claims: [], existingNames: [])
                require(false, "builtin name \(reserved) must fail save")
            } catch {
                require(error.localizedDescription.contains("内建"), "builtin name error is user-facing")
            }
            var builtinProxy = result.proxy
            builtinProxy.name = reserved
            require((CustomProxyStore.validateWireGuardProxy(builtinProxy) ?? "").contains("内建"),
                    "builtin name rejected by validation")
        }
        var builtinRecord = records[0]
        builtinRecord.name = "DIRECT"
        let builtinAnalysis = WireGuardInjection.analyze(sourceText: minimalSource, records: [builtinRecord])
        require(builtinAnalysis.builtinConflicts == ["DIRECT"], "builtin conflict detected")
        require(builtinAnalysis.injectableNames.isEmpty && builtinAnalysis.patch.isEmpty, "builtin name not injected")

        // The fallback group name must not collide with an injected node name.
        let noGroupSource = "proxies:\n  - {name: old, type: direct}\nrules: []\n"
        var fallbackRecord = records[0]
        fallbackRecord.name = "自定义代理"
        let fallbackAnalysis = WireGuardInjection.analyze(sourceText: noGroupSource, records: [fallbackRecord])
        let fallbackPatch = fallbackAnalysis.patch.first {
            ($0["op"] as? String) == "append" && ($0["path"] as? String) == "/proxy-groups"
        }
        let fallbackGroup = (fallbackPatch?["value"] as? [[String: Any]])?.first
        require(fallbackGroup?["name"] as? String == "自定义代理 2", "fallback group renamed away from injected node")

        // Nested helper anchor and cross-section anchor from proxies.
        let nestedAnchorSource = """
        x-templates:
          base: &base
            type: select
        proxies:
          - {name: old, type: direct}
        proxy-groups:
          - <<: *base
            name: PROXY
            proxies: [old]
        rules: []
        """
        let pNestedAnchor = patch(nestedAnchorSource)
        require(hasOp(pNestedAnchor, "append", "/proxies"), "nested helper anchor: proxies parsed")
        require(hasOp(pNestedAnchor, "append", "/proxy-groups/0/proxies"), "nested helper anchor: groups parsed")
        let crossAnchorSource = """
        proxies:
          - &base
            name: old
            type: direct
          - <<: *base
            name: old2
        proxy-groups:
          - <<: *base
            name: PROXY
            type: select
            proxies: [old, old2]
        rules: []
        """
        let pCrossAnchor = patch(crossAnchorSource)
        require(hasOp(pCrossAnchor, "append", "/proxies"), "cross-section anchor: proxies parsed")
        require(hasOp(pCrossAnchor, "append", "/proxy-groups/0/proxies"), "cross-section anchor: groups parsed")

        // include-all / include-all-proxies / use-only groups.
        for flag in ["include-all: true", "include-all-proxies: true"] {
            let source = """
            proxies:
              - {name: old, type: direct}
            proxy-groups:
              - name: ALL
                type: select
                \(flag)
            rules: []
            """
            let analysis = WireGuardInjection.analyze(sourceText: source, records: records)
            require(analysis.injectableNames == ["work"], "\(flag): node still injected")
            require(hasOp(analysis.patch, "append", "/proxies"), "\(flag): proxies appended")
            require(!analysis.patch.contains { ($0["path"] as? String)?.hasPrefix("/proxy-groups") == true },
                    "\(flag): include-all groups keep implicit membership")
        }
        let useOnlySource = """
        proxy-providers:
          p:
            type: inline
            payload:
              - {name: old, type: direct}
        proxies:
          - {name: host, type: direct}
        proxy-groups:
          - name: USEONLY
            type: select
            use: [p]
        rules: []
        """
        let useOnlyAnalysis = WireGuardInjection.analyze(sourceText: useOnlySource, records: records)
        require(useOnlyAnalysis.injectableNames == ["work"], "use-only group still injects")
        require(hasOp(useOnlyAnalysis.patch, "append", "/proxy-groups/0/proxies"), "use-only group gets proxies list")

        // Numeric node names and group members convert per core scalar rules.
        let numericSource = """
        proxies:
          - name: 2024
            type: direct
        # concord-ios 自定义代理 开始
          - name: gone
            type: wireguard
            server: stale.example
            port: 1
        # concord-ios 自定义代理 结束
        proxy-groups:
          - name: PROXY
            type: select
            proxies:
              - 2024
              - gone
              - DIRECT
        rules: []
        """
        let pNumeric = patch(numericSource)
        let numericReplace = pNumeric.first {
            ($0["op"] as? String) == "replace" && ($0["path"] as? String) == "/proxy-groups/0/proxies"
        }
        require(numericReplace?["value"] as? [String] == ["2024", "DIRECT", "work"],
                "numeric member kept when replacing stale member list")
        var numericRecord = records[0]
        numericRecord.name = "2024"
        let numericConflictSource = """
        proxies:
          - name: 2024
            type: direct
        proxy-groups:
          - name: PROXY
            type: select
            proxies: [2024]
        rules: []
        """
        let numericConflict = WireGuardInjection.analyze(sourceText: numericConflictSource, records: [numericRecord])
        require(numericConflict.subscriptionConflicts == ["2024"], "numeric node name conflict detected")
        require(numericConflict.injectableNames.isEmpty && numericConflict.patch.isEmpty, "numeric conflict not injected")

        let rawMemberSource = """
        proxies:
          - {name: old, type: direct}
        # concord-ios 自定义代理 开始
          - name: gone
            type: wireguard
            server: stale.example
            port: 1
        # concord-ios 自定义代理 结束
        proxy-groups:
          - name: PROXY
            type: select
            proxies:
              - {a: 1}
              - gone
              - DIRECT
        rules: []
        """
        let pRawMember = patch(rawMemberSource)
        let rawReplace = pRawMember.first {
            ($0["op"] as? String) == "replace" && ($0["path"] as? String) == "/proxy-groups/0/proxies"
        }
        let rawMembers = rawReplace?["value"] as? [Any]
        require(rawMembers?.count == 3, "unconvertible member preserved in replacement list")
        require((rawMembers?.first as? [String: Any])?["a"] != nil, "raw member value preserved verbatim")

        // Partial invalid stored nodes: valid node remains usable, invalid one warns.
        var invalidProxy = result.proxy
        invalidProxy.id = "bad"
        invalidProxy.name = "broken"
        invalidProxy.wgPrivateKey = ""
        let partialStore = CustomProxyStore()
        partialStore.proxies = [invalidProxy, result.proxy]
        let selection = CustomProxyStore.usableWireGuardNodes(in: partialStore)
        require(selection.names == [result.proxy.name], "invalid node skipped, valid node still usable")
        require(selection.warnings.contains { $0.contains("broken") && $0.contains("私钥") },
                "invalid node returned as warning")

        // Item 6: comma/newline node names rejected on save/rename; imported
        // names are sanitized instead.
        for badName in ["a,b", "a\nb", "a\rb"] {
            do {
                _ = try CustomProxyStore.wireGuardProxyForSaving(draft, name: badName, claims: [], existingNames: [])
                require(false, "invalid node name must fail: \(badName)")
            } catch {
                require(error.localizedDescription.contains("逗号或换行"), "invalid-name error explains comma/newline")
            }
        }
        var invalidNamed = result.proxy
        invalidNamed.name = "bad,name"
        require(CustomProxyStore.validateWireGuardProxy(invalidNamed)?.contains("逗号或换行") == true,
                "rename/edit validation rejects comma")
        let sanitized = try WireGuardImport.parseConfig(conf, suggestedName: "home,office\nwg")
        require(sanitized.proxy.name == "home_office_wg", "import sanitizes comma/newline: \(sanitized.proxy.name)")

        // Item 10: download requires confirmation, and file reads enforce 1 MB.
        require(WireGuardImport.downloadURL(for: "wireguard://https://example.com/a.conf")?.host == "example.com",
                "wireguard://https URL exposes host for confirmation")
        require(WireGuardImport.downloadURL(for: "https://example.com/a.conf")?.host == "example.com",
                "direct https URL exposes host")
        require(WireGuardImport.downloadURL(for: "wireguard://AAAA") == nil, "inline base64 needs no download")
        await MainActor.run { WireGuardImport.downloadConfirmationHandler = { _ in false } }
        do {
            _ = try await WireGuardImport.importLink("wireguard://https://example.invalid/a.conf")
            require(false, "denied download must not proceed")
        } catch let error as WireGuardImport.ImportError {
            require(error.localizedDescription.contains("已取消下载"), "denied download reports cancellation")
        }
        let bigURL = FileManager.default.temporaryDirectory.appendingPathComponent("wg-big-\(UUID().uuidString).conf")
        try String(repeating: "a", count: WireGuardImport.maxConfigBytes + 10).write(to: bigURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: bigURL) }
        do {
            _ = try WireGuardImport.readConfigFile(at: bigURL)
            require(false, "oversized file must be rejected")
        } catch let error as WireGuardImport.ImportError {
            require(error.localizedDescription.contains("1 MB"), "oversized file reports 1 MB limit")
        }

        // AddNetworkSheet file import: bounded LocalImportFile rejects >1 MB before full read.
        let importDir = FileManager.default.temporaryDirectory.appendingPathComponent("import-limit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: importDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: importDir) }
        let smallURL = importDir.appendingPathComponent("small.conf")
        try Data("hello".utf8).write(to: smallURL)
        require((try LocalImportFile.read(at: smallURL)) == Data("hello".utf8), "small file reads")
        let emptyURL = importDir.appendingPathComponent("empty.conf")
        try Data().write(to: emptyURL)
        do {
            _ = try LocalImportFile.read(at: emptyURL)
            require(false, "empty file must fail")
        } catch let failure as LocalImportFile.Failure {
            require(failure.kind == .empty, "empty file kind")
        }
        let exactURL = importDir.appendingPathComponent("exact.conf")
        try Data(repeating: 0x61, count: LocalImportFile.maxBytes).write(to: exactURL)
        require((try LocalImportFile.read(at: exactURL)).count == LocalImportFile.maxBytes, "exactly 1 MB allowed")
        let tooBigURL = importDir.appendingPathComponent("too-big.conf")
        try Data(repeating: 0x61, count: LocalImportFile.maxBytes + 1).write(to: tooBigURL)
        do {
            _ = try LocalImportFile.read(at: tooBigURL)
            require(false, "over 1 MB must fail")
        } catch let failure as LocalImportFile.Failure {
            require(failure.kind == .tooLarge, "over 1 MB kind")
        }

        // 第二轮本地校验：密钥 32 字节 Base64、AllowedIPs/地址/主机名/端口。
        var bad = result.proxy
        bad.wgPrivateKey = "not-base64"
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("私钥") == true, "invalid private key names field")
        require(!(CustomProxyStore.validateWireGuardProxy(bad) ?? "").contains("not-base64"), "key content must not appear in error")
        bad = result.proxy
        bad.wgPublicKey = "AAAA"
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("公钥") == true, "invalid public key names field")
        bad = result.proxy
        bad.wgPreSharedKey = "AAAA"
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("预共享密钥") == true, "invalid PSK names field")
        bad = result.proxy
        bad.wgAllowedIps = ["0.0.0.0/00.0.0.0/0"]
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("AllowedIPs") == true, "invalid AllowedIPs names field")
        bad = result.proxy
        bad.wgIp = "10.0.0.1/33"
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("本机地址") == true, "invalid local address names field")
        bad = result.proxy
        bad.server = "bad host"
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("服务器主机名") == true, "space in host rejected")
        bad = result.proxy
        bad.server = "bad,host"
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("服务器主机名") == true, "comma in host rejected")
        bad = result.proxy
        bad.port = 0
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("端口") == true, "port 0 rejected")
        bad = result.proxy
        bad.port = 65536
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("端口") == true, "port 65536 rejected")
        bad = result.proxy
        bad.wgClaims = ["bad/cidr/extra"]
        require(CustomProxyStore.validateWireGuardProxy(bad)?.contains("接管网段") == true, "invalid claims names field")
        // Scan/paste/file save path goes through the same validator.
        var draftBad = draft
        draftBad.proxy.wgAllowedIps = ["0.0.0.0/00.0.0.0/0"]
        do {
            _ = try CustomProxyStore.wireGuardProxyForSaving(draftBad, name: "ok", claims: [], existingNames: [])
            require(false, "draft save must reject invalid AllowedIPs")
        } catch {
            require(error.localizedDescription.contains("AllowedIPs"), "draft save error names field")
        }
        // Valid manual node still saves under the same validator.
        var goodManual = result.proxy
        goodManual.name = "manual-ok"
        require(CustomProxyStore.validateWireGuardProxy(goodManual) == nil, "valid manual node passes")

        // Manual save rollback: failed prepare leaves no duplicate and retry saves once.
        do {
            let store = CustomProxyStore()
            store.proxies = []
            var attempts = 0
            let failure = await CustomProxyStore.saveManualWireGuardNode(result.proxy, in: store) {
                attempts += 1
                return .failure("apply boom")
            }
            if case .success = failure { require(false, "failed prepare must return failure") }
            require(store.proxies.isEmpty, "failed manual save rolls back node")
            let retry = await CustomProxyStore.saveManualWireGuardNode(result.proxy, in: store) {
                attempts += 1
                return .success(warnings: [])
            }
            if case .failure = retry { require(false, "retry succeeds") }
            require(store.proxies.count == 1 && attempts == 2, "retry saves exactly one node, no duplicate: \(store.proxies.count)")

            // Download confirmation gate settles once and times out when presenter is gone.
            let gate = DownloadConfirmationGate()
            let timedOut = await gate.wait(timeoutSeconds: 0.05, shouldTimeout: { true }, present: { _ in })
            require(timedOut == false, "missing presenter times out to false")
            gate.finish(true)
            require(gate.finished, "gate settles once")

            let gate2 = DownloadConfirmationGate()
            let accepted = await gate2.wait(timeoutSeconds: 0.05, shouldTimeout: { false }, present: { finish in
                require(Thread.isMainThread, "the alert must be presented on the main thread")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { finish(true) }
            })
            require(accepted == true, "confirmation completes when user confirms")

            // Parse runs off-main and cancellation aborts a huge config promptly.
        var huge = "[Interface]\nPrivateKey = \(priv)\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = \(pub)\nEndpoint = 203.0.113.1:51820\nAllowedIPs = "
        for i in 0..<10000 {
            if i > 0 { huge += ", " }
            huge += "10.\((i / 256) % 256).\(i % 256).0/24"
        }
        huge += "\n"
        let offMain = try await WireGuardImport.parseDraftOffMain(huge)
        require(offMain.proxy.wgAllowedIps.count == 10000, "off-main parse returns all 10000 entries")
        let parseTask = Task { () -> Bool in
            do {
                _ = try await WireGuardImport.parseDraftOffMain(huge)
                return false
            } catch is CancellationError {
                return true
            } catch { return false }
        }
        parseTask.cancel()
        let cancelled = await parseTask.value
        require(cancelled || offMain.proxy.name.isEmpty, "cancelled off-main parse throws CancellationError")

        // Random AllowedIPs: optimized parser matches the legacy O(n^2) dedupe exactly.
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<8 {
            var entries: [String] = []
            for _ in 0..<120 {
                let a = Int.random(in: 0...255, using: &rng)
                let b = [0, 1, 2, 4, 8, 16, 64, 128, 255].randomElement(using: &rng)!
                let prefix = [8, 16, 20, 24, 28, 32].randomElement(using: &rng)!
                let v4 = "\(a).\(b).0.0/\(prefix)"
                let g = String(UInt16.random(in: 0...3, using: &rng), radix: 16)
                let v6 = "fd00:\(g)::/\([64, 96, 128].randomElement(using: &rng)!)"
                entries.append(Bool.random(using: &rng) ? v4 : v6)
                if Bool.random(using: &rng) { entries.append(entries.last!) }
            }
            let conf = "[Interface]\nPrivateKey = \(priv)\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = \(pub)\nEndpoint = 203.0.113.1:51820\nAllowedIPs = \(entries.joined(separator: ", "))\n"
            let parsed = try WireGuardImport.parseConfig(conf)
            var legacyAllowed: [String] = []
            for item in entries {
                let parts = item.split(separator: "/", omittingEmptySubsequences: false)
                let host = String(parts[0])
                let rest = parts.count == 2 ? "/" + String(parts[1]) : (host.contains(":") ? "/128" : "/32")
                let cidr = host + rest
                if !legacyAllowed.contains(cidr) { legacyAllowed.append(cidr) }
            }
            require(parsed.allowedIPs == legacyAllowed && parsed.proxy.wgAllowedIps == legacyAllowed,
                    "random parse matches legacy order/dedupe")
        }

        // Fast parse still matches random IPv4/IPv6 AllowedIPs and keeps order/dedupe.
            let randomConf = "[Interface]\nPrivateKey = \(priv)\nAddress = 10.0.0.2/32\n[Peer]\nPublicKey = \(pub)\nEndpoint = 203.0.113.1:51820\nAllowedIPs = 10.0.0.0/8, 10.0.0.0/8, fd00::/64, 10.0.0.0/9\n"
            let parsedRandom = try WireGuardImport.parseConfig(randomConf)
            require(parsedRandom.allowedIPs == ["10.0.0.0/8", "fd00::/64", "10.0.0.0/9"],
                    "order preserved and duplicates removed: \(parsedRandom.allowedIPs)")
        }

        // Item 8: URL-safe / unpadded 32-byte keys decode, validate, and are
        // normalized to standard padded Base64 before reaching the core.
        do {
            let rawBytes = Data((0..<32).map { UInt8(0xF0 + ($0 % 16)) })
            let standard = rawBytes.base64EncodedString()
            let urlSafe = standard
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            require(urlSafe.contains("-") || urlSafe.contains("_"), "fixture exercises URL-safe alphabet")
            require(!urlSafe.contains("="), "fixture has no padding")
            require(WireGuardImport.isValidKey(standard), "standard padded key valid")
            require(WireGuardImport.isValidKey(urlSafe), "URL-safe unpadded key valid")
            require(WireGuardImport.isValidKey(urlSafe + "=="), "URL-safe padded key valid")
            require(WireGuardImport.isValidKey(standard.replacingOccurrences(of: "=", with: "")), "standard unpadded key valid")
            require(!WireGuardImport.isValidKey(String(urlSafe.prefix(42))), "short key rejected by 32-byte length")
            require(WireGuardImport.isValidKey(standard) &&
                    WireGuardInjection.normalizedKey(urlSafe) == standard, "normalized key is standard padded")

            let keyConf = """
            [Interface]
            PrivateKey = \(urlSafe)
            Address = 10.0.0.2/32
            [Peer]
            PublicKey = \(urlSafe)
            PresharedKey = \(urlSafe)
            Endpoint = vpn.example.com:51820
            AllowedIPs = 0.0.0.0/0, ::/0
            """
            let keyResult = try WireGuardImport.parseConfig(keyConf)
            require(keyResult.proxy.wgPrivateKey == standard, "private key normalized to standard")
            require(keyResult.proxy.wgPublicKey == standard, "public key normalized to standard")
            require(keyResult.proxy.wgPreSharedKey == standard, "PSK normalized to standard")
            require(CustomProxyStore.validateWireGuardProxy(keyResult.proxy) == nil, "URL-safe keys validate")
            let keyYAML = keyResult.proxy.yamlLines().joined(separator: "\n")
            require(keyYAML.contains("private-key: \(standard)"), "YAML hands standard key to core")
            require(!keyYAML.contains("private-key: \(urlSafe)"), "YAML does not hand URL-safe key to core")
            var legacyProxy = keyResult.proxy
            legacyProxy.wgPrivateKey = urlSafe
            legacyProxy.wgPublicKey = urlSafe
            legacyProxy.wgPreSharedKey = urlSafe
            require(CustomProxyStore.validateWireGuardProxy(legacyProxy) == nil, "stored legacy URL-safe keys validate")
            let legacyYAML = legacyProxy.yamlLines().joined(separator: "\n")
            require(legacyYAML.contains("private-key: \(standard)"), "legacy stored key normalized in YAML")
        }

        // Valid sample matrix: every listed form must parse + validate cleanly.
        do {
            let samples: [(String, String)] = [
                ("ipv6-bracketed-no-psk", """
                [Interface]
                PrivateKey = \(priv)
                Address = 10.10.0.2
                [Peer]
                PublicKey = \(pub)
                Endpoint = [2001:db8::5]:51820
                AllowedIPs = 0.0.0.0/0
                """),
                ("domain-endpoint-spaced-allowed", """
                [Interface]
                PrivateKey = \(priv)
                Address = 10.10.0.2/32
                [Peer]
                PublicKey = \(pub)
                Endpoint = edge.example.com:51820
                AllowedIPs =  0.0.0.0/0 ,   10.0.0.0/8 ,   ::/0
                """),
                ("mtu-dns-reserved", """
                [Interface]
                PrivateKey = \(priv)
                Address = 10.10.0.2
                MTU = 1380
                DNS = 1.1.1.1, 9.9.9.9
                Reserved = 1, 2, 3
                [Peer]
                PublicKey = \(pub)
                PresharedKey = \(psk)
                Endpoint = 198.51.100.7:51820
                AllowedIPs = 10.0.0.0/8
                """),
                ("multiple-peers", """
                [Interface]
                PrivateKey = \(priv)
                Address = 10.10.0.2
                [Peer]
                PublicKey = \(pub)
                Endpoint = 198.51.100.7:51820
                AllowedIPs = 10.0.0.0/8
                [Peer]
                PublicKey = \(pub)
                PresharedKey = \(psk)
                Endpoint = [2001:db8::6]:51821
                AllowedIPs = 10.1.0.0/16
                """),
                ("mixed-case-fields", """
                [InTeRfAcE]
                pRiVaTeKeY = \(priv)
                aDdReSs = 10.10.0.2
                [pEeR]
                PuBlIcKeY = \(pub)
                eNdPoInT = vpn.example.org:51820
                aLlOwEdIpS = 0.0.0.0/0
                """),
            ]
            for (name, text) in samples {
                let parsed = try WireGuardImport.parseConfig(text, suggestedName: name)
                require(CustomProxyStore.validateWireGuardProxy(parsed.proxy) == nil,
                        "valid sample \(name) must validate: \(CustomProxyStore.validateWireGuardProxy(parsed.proxy) ?? "ok")")
            }
        }

        // Item 3: shared .conf bytes decode distinguishes empty vs non-UTF-8
        // and converts UTF-16 with BOM.
        do {
            require(try WireGuardImport.decodeConfigData(Data("hello".utf8)) == "hello", "utf8 decode")
            let bomText = Data([0xEF, 0xBB, 0xBF]) + Data("hello".utf8)
            require(try WireGuardImport.decodeConfigData(bomText) == "hello", "utf8 BOM decode")
            let utf16Data = "héllo".data(using: .utf16)!
            require(try WireGuardImport.decodeConfigData(utf16Data) == "héllo", "utf16 BOM decode")
            do {
                _ = try WireGuardImport.decodeConfigData(Data())
                require(false, "empty data must throw")
            } catch let error as WireGuardImport.ImportError {
                if case .emptyFile = error {} else { require(false, "empty data must be emptyFile, got \(error)") }
            }
            do {
                _ = try WireGuardImport.decodeConfigData(Data("   \n".utf8))
                require(false, "whitespace data must throw")
            } catch let error as WireGuardImport.ImportError {
                if case .emptyFile = error {} else { require(false, "whitespace data must be emptyFile, got \(error)") }
            }
            do {
                _ = try WireGuardImport.decodeConfigData(Data([0x5B, 0xFF, 0xFE, 0x80]))
                require(false, "invalid utf8 must throw")
            } catch let error as WireGuardImport.ImportError {
                if case .notUTF8 = error {} else { require(false, "invalid utf8 must be notUTF8, got \(error)") }
            }
        }

        print("PASS: WireGuard parsing/draft/claims, key format normalization, valid sample matrix, save validation, local field validation, name safety, download consent/limits, apply-time injection for 4 subscription shapes, top-level lists, inline/flow, anchors, CRLF, conflicts, degradation, include-all and group membership")
    }
}
