import Foundation
#if canImport(os)
import os
#endif

// MARK: - Stash profile compatibility (apply-time only)
//
// Stash writes a few fields with different names (and one type alias)
// than the core reads. The user's subscription file is never edited:
// this pure transform runs on the final config text handed to the
// core (the shared config.yaml / config.apply source).
//
// Only the target sections are parsed (with the shared YamlParser),
// reusing the same section-extraction approach as WireGuardInjection
// so a 50,000-rule profile is never parsed as a whole. A section
// with no Stash-only tokens is skipped without parsing at all.
//
// Converted fields (only when the standard field is missing/empty):
//   hysteria2 / hy2 : auth -> password, mport -> ports,
//                     server-cert-fingerprint -> fingerprint
//                     (64 hex digits, optional colons, normalized)
//   vless (ws)      : ws-path -> ws-opts.path,
//                     ws-headers -> ws-opts.headers
//   dns             : follow-rules -> respect-rules, only when
//                     proxy-server-nameserver is non-empty
// hy2 type is normalized to hysteria2 (the core does not know hy2).
// hysteria (v1) auth and openvpn auth are never touched.
//
// Only the lines of a converted field change; every other byte stays (see
// YamlPatch.swift). The section is read again afterwards and compared with
// what the conversion should give. A node that cannot be changed that way
// keeps its original text and is reported in `notices`.

enum StashCompat {
    /// What was left as it is. Shown to the user, so it carries no values.
    enum Notice: Equatable {
        case proxiesUnreadable
        case dnsUnreadable
        case nodesNotConverted(Int)
        case dnsNotConverted
        case invalidFingerprint(Int)
        case invalidPorts(Int)
        case followRulesNeedsResolver

        /// For the log.
        var text: String {
            switch self {
            case .proxiesUnreadable:
                return "proxies 段解析失败，已跳过 Stash 兼容转换"
            case .dnsUnreadable:
                return "dns 段解析失败，已跳过 Stash 兼容转换"
            case .nodesNotConverted(let count):
                return "有 \(count) 个节点的 Stash 写法无法安全改写，已保留原文"
            case .dnsNotConverted:
                return "dns.follow-rules 无法安全改写，已保留原文"
            case .invalidFingerprint(let count):
                return "有 \(count) 个 hysteria2 节点的 server-cert-fingerprint 不是可转换的 SHA-256 指纹（需 64 位十六进制，可带冒号），已保留原值且未修改证书校验设置"
            case .invalidPorts(let count):
                return "有 \(count) 个 hysteria2 节点的 mport 不是可转换的端口值，已保留原样"
            case .followRulesNeedsResolver:
                return "dns.follow-rules 未转换：dns.proxy-server-nameserver 为空（若改为 respect-rules 整份配置会被核心拒绝），已保持原样；核心会忽略 follow-rules，DNS 不按规则走代理"
            }
        }
    }

    struct Output {
        let text: String
        let notices: [Notice]
        let changed: Bool

        var warnings: [String] { notices.map(\.text) }
    }

#if canImport(os)
    private static let logger = Logger(subsystem: AppIdentity.logSubsystem, category: "StashCompat")
#endif

    static func logWarnings(_ warnings: [String]) {
#if canImport(os)
        for warning in warnings {
            logger.warning("\(warning, privacy: .public)")
        }
#endif
    }

    /// Transform a profile text for the core. Pure and idempotent.
    static func transform(_ text: String) -> Output {
        guard !text.isEmpty else { return Output(text: text, notices: [], changed: false) }
        let lines = text.components(separatedBy: "\n")
        let sections = locateSections(lines)
        var notices: [Notice] = []
        var replacements: [(section: Section, text: String)] = []

        for section in sections {
            // Cheap line scan before parsing: a large profile with no
            // Stash-only field never pays for YAML parsing.
            let tokens: [String]
            switch section.key {
            case "proxies": tokens = ["auth", "mport", "server-cert-fingerprint", "hy2", "ws-path", "ws-headers"]
            case "dns": tokens = ["follow-rules"]
            default: continue
            }
            // The field may also come from an anchor in another section
            // (`<<: *base`); that text is only collected when one is used.
            let helpers = anchorText(for: section, sections: sections, lines: lines)
            guard lines[section.start..<section.end].contains(where: { line in
                tokens.contains { containsASCII(line, $0) }
            }) || tokens.contains(where: { containsASCII(helpers, $0) }) else { continue }
            let source = sectionText(section, lines: lines)
            guard let value = parseSection(section.key, text: source, helpers: helpers) else {
                notices.append(section.key == "proxies" ? .proxiesUnreadable : .dnsUnreadable)
                continue
            }
            let result = section.key == "proxies"
                ? convertProxies(source, value: value, helpers: helpers)
                : convertDNS(source, value: value, helpers: helpers)
            notices.append(contentsOf: result.notices)
            if let changed = result.text { replacements.append((section, changed)) }
        }
        guard !replacements.isEmpty else {
            return Output(text: text, notices: notices, changed: false)
        }
        var output = lines
        for (section, changed) in replacements.sorted(by: { $0.section.start > $1.section.start }) {
            output.replaceSubrange(section.start..<section.end, with: changed.components(separatedBy: "\n"))
        }
        let newText = output.joined(separator: "\n")
        return Output(text: newText, notices: notices, changed: newText != text)
    }

    /// The parsed value of one top-level section, without parsing rules or
    /// the rest of a large profile. Used by DnsPolicy to read the profile's
    /// own dns section.
    /// `keepKeyOrder`: see YamlParser.keyOrderEntry.
    static func sectionValue(_ key: String, in text: String, keepKeyOrder: Bool = false) -> JSONValue? {
        guard !text.isEmpty else { return nil }
        let lines = text.components(separatedBy: "\n")
        let sections = locateSections(lines)
        guard let section = sections.first(where: { $0.key == key }) else { return nil }
        return parseSection(key, text: sectionText(section, lines: lines),
                            helpers: anchorText(for: section, sections: sections, lines: lines),
                            keepKeyOrder: keepKeyOrder)
    }

    /// Convenience for Data callers.
    static func transform(data: Data) -> (data: Data, output: Output) {
        guard let text = String(data: data, encoding: .utf8) else {
            return (data, Output(text: "", notices: [], changed: false))
        }
        let out = transform(text)
        return (out.changed ? Data(out.text.utf8) : data, out)
    }

    // MARK: Field conversion

    private static func isMissingOrEmpty(_ value: JSONValue?) -> Bool {
        guard let value else { return true }
        switch value {
        case .null:
            return true
        case .string(let text):
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .array(let items):
            return items.isEmpty
        case .object(let dict):
            return dict.isEmpty
        default:
            return false
        }
    }

    /// Text or a number: something YAML writes in one piece. Not the same as
    /// having a `textValue`: `12e45678` is a password, but too big a number.
    private static func isSingleValue(_ value: JSONValue?) -> Bool {
        switch value {
        case .string?, .int?, .double?, .bool?: return true
        default: return false
        }
    }

    private static func textValue(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let text):
            return text.isEmpty ? nil : text
        case .int(let number):
            return String(number)
        case .double(let number):
            return number.isFinite ? "\(number)" : nil
        case .bool(let flag):
            return flag ? "true" : "false"
        default:
            return nil
        }
    }

    /// Core's TLS pin parser removes ':' and hex-decodes exactly 32 bytes.
    static func normalizedFingerprint(_ value: JSONValue?) -> String? {
        guard case .string(let raw)? = value else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let compact = trimmed.replacingOccurrences(of: ":", with: "")
        guard compact.count == 64 else { return nil }
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard compact.unicodeScalars.allSatisfy({ hex.contains($0) }) else { return nil }
        return compact.lowercased()
    }

    /// The fields only Stash writes; the core ignores them.
    private static let stashOnlyFields: Set<String> = [
        "auth", "mport", "server-cert-fingerprint", "ws-path", "ws-headers",
    ]

    /// One field to write into a node.
    private struct Change {
        let field: String
        /// The Stash field it comes from; renamed in place when possible.
        var source: String?
        /// The YAML text to write and what it reads back as.
        let yaml: String
        let value: JSONValue
    }

    private struct NodePlan {
        var changes: [Change] = []
        /// ws-opts.path / ws-opts.headers to add.
        var webSocket: [Change] = []
        var cannotConvert = false
        var invalidFingerprint = false
        var invalidPorts = false

        var isEmpty: Bool { changes.isEmpty && webSocket.isEmpty }
    }

    private static func makePlan(_ node: [String: JSONValue], map: YamlPatch.Mapping?,
                             in patch: YamlPatch) -> NodePlan {
        var plan = NodePlan()
        let type = (node["type"].flatMap { textValue($0) } ?? "").lowercased()

        func add(_ field: String, from source: String, to list: WritableKeyPath<NodePlan, [Change]>) {
            guard let map, let scalar = patch.scalar(source, in: map, parsed: node[source]) else {
                plan.cannotConvert = true
                return
            }
            plan[keyPath: list].append(Change(field: field, source: source, yaml: scalar.yaml, value: scalar.value))
        }

        if type == "hysteria2" || type == "hy2" {
            if type == "hy2" {
                plan.changes.append(Change(field: "type", yaml: "hysteria2", value: .string("hysteria2")))
            }
            if isMissingOrEmpty(node["password"]), !isMissingOrEmpty(node["auth"]), isSingleValue(node["auth"]) {
                add("password", from: "auth", to: \.changes)
            }
            if isMissingOrEmpty(node["ports"]), !isMissingOrEmpty(node["mport"]) {
                if isSingleValue(node["mport"]) {
                    add("ports", from: "mport", to: \.changes)
                } else {
                    plan.invalidPorts = true
                }
            }
            if isMissingOrEmpty(node["fingerprint"]), let source = node["server-cert-fingerprint"],
               !isMissingOrEmpty(source) {
                let written = map.flatMap { patch.scalar("server-cert-fingerprint", in: $0, parsed: source) }
                if let fingerprint = normalizedFingerprint(written?.value ?? source) {
                    plan.changes.append(Change(field: "fingerprint", source: "server-cert-fingerprint",
                                               yaml: YamlPatch.quote(fingerprint), value: .string(fingerprint)))
                } else {
                    plan.invalidFingerprint = true
                }
            }
        } else if type == "vless", (node["network"].flatMap { textValue($0) } ?? "").lowercased() == "ws" {
            let options: [String: JSONValue]
            switch node["ws-opts"] {
            case .object(let existing)?: options = existing
            case nil, .null?: options = [:]
            default: return plan
            }
            if isMissingOrEmpty(options["path"]), !isMissingOrEmpty(node["ws-path"]), isSingleValue(node["ws-path"]) {
                add("path", from: "ws-path", to: \.webSocket)
            }
            if isMissingOrEmpty(options["headers"]), case .object(let headers)? = node["ws-headers"], !headers.isEmpty {
                if let map, let text = patch.flowText("ws-headers", in: map, parsed: headers) {
                    plan.webSocket.append(Change(field: "headers", yaml: text, value: .object(headers)))
                } else {
                    plan.cannotConvert = true
                }
            }
        }
        // Half a conversion is worse than a node left alone.
        if plan.cannotConvert { plan.changes = []; plan.webSocket = [] }
        return plan
    }

    private static func convertProxies(_ source: String, value: JSONValue,
                                       helpers: String) -> (text: String?, notices: [Notice]) {
        guard case .array(let items) = value else { return (nil, []) }
        let patch = YamlPatch(source)
        let maps = patch.sequenceOfMappings(count: items.count)
        var plans: [Int: NodePlan] = [:]
        var edits: [Int: [YamlPatch.Edit]] = [:]
        var notConverted = Set<Int>()
        for (index, item) in items.enumerated() {
            guard case .object(let node) = item else { continue }
            let map = maps?[index]
            let plan = makePlan(node, map: map, in: patch)
            plans[index] = plan
            if plan.cannotConvert { notConverted.insert(index) }
            guard !plan.isEmpty else { continue }
            if let map, let nodeEdits = makeEdits(plan, node: node, map: map, in: patch) {
                edits[index] = nodeEdits
            } else {
                notConverted.insert(index)
            }
        }

        /// Nodes that do not read back as planned; nil when unreadable.
        func mismatches(_ text: String) -> [Int]? {
            guard case .array(let after)? = parseSection("proxies", text: text, helpers: helpers),
                  after.count == items.count else { return nil }
            return items.indices.filter { index in
                guard case .object(let old) = items[index], let plan = plans[index], !plan.isEmpty else {
                    return after[index] != items[index]
                }
                guard case .object(let new) = after[index] else { return true }
                // Merged in from a node that was converted itself.
                let expected = edits[index] == nil ? old : planned(plan, node: old)
                return expected.filter { !stashOnlyFields.contains($0.key) }
                    != new.filter { !stashOnlyFields.contains($0.key) }
            }
        }

        var text: String?
        // Usually once; again only after taking back edits that did not
        // read back as planned.
        while !edits.isEmpty {
            let candidate = patch.applying(edits.values.flatMap { $0 })
            let wrong = mismatches(candidate)
            if wrong?.isEmpty == true { text = candidate; break }
            var takeBack = (wrong ?? []).filter { edits[$0] != nil }
            // An unrelated node changed: it shares an anchor with one of ours.
            if takeBack.isEmpty { takeBack = edits.keys.filter { maps?[$0]?.isAnchored == true } }
            if takeBack.isEmpty { takeBack = Array(edits.keys) }
            for index in takeBack {
                edits[index] = nil
                notConverted.insert(index)
            }
        }
        var notices: [Notice] = []
        let fingerprints = plans.values.filter(\.invalidFingerprint).count
        let ports = plans.values.filter(\.invalidPorts).count
        if fingerprints > 0 { notices.append(.invalidFingerprint(fingerprints)) }
        if ports > 0 { notices.append(.invalidPorts(ports)) }
        if !notConverted.isEmpty { notices.append(.nodesNotConverted(notConverted.count)) }
        return (text, notices)
    }

    private static func planned(_ plan: NodePlan, node: [String: JSONValue]) -> [String: JSONValue] {
        var out = node
        for change in plan.changes { out[change.field] = change.value }
        if !plan.webSocket.isEmpty {
            var options: [String: JSONValue] = [:]
            if case .object(let existing)? = node["ws-opts"] { options = existing }
            for change in plan.webSocket { options[change.field] = change.value }
            out["ws-opts"] = .object(options)
        }
        return out
    }

    private static func makeEdits(_ plan: NodePlan, node: [String: JSONValue], map: YamlPatch.Mapping,
                                  in patch: YamlPatch) -> [YamlPatch.Edit]? {
        var edits: [YamlPatch.Edit] = []
        for change in plan.changes {
            edits += patch.write(change.field, yaml: change.yaml, renaming: change.source, in: map)
        }
        guard !plan.webSocket.isEmpty else { return edits }
        // ws-path / ws-headers stay where they are (the core ignores them);
        // only ws-opts is added or completed.
        let fields = plan.webSocket.map { ($0.field, $0.yaml) }
        guard let entry = map["ws-opts"] else {
            guard node["ws-opts"] == nil else { return nil }
            let inline = "{" + fields.map { "\($0.0): \($0.1)" }.joined(separator: ", ") + "}"
            return edits + patch.write("ws-opts", yaml: inline, renaming: nil, in: map)
        }
        if patch.isBlank(entry) {
            let inline = "{" + fields.map { "\($0.0): \($0.1)" }.joined(separator: ", ") + "}"
            return edits + patch.write("ws-opts", yaml: inline, renaming: nil, in: map)
        }
        guard let options = patch.mapping(of: entry, in: map) else { return nil }
        for (field, yaml) in fields {
            edits += patch.write(field, yaml: yaml, renaming: nil, in: options)
        }
        return edits
    }

    private static func hasNonEmptyProxyServerNameserver(_ dns: [String: JSONValue]) -> Bool {
        guard case .array(let servers)? = dns["proxy-server-nameserver"] else { return false }
        return servers.contains { server in
            if let text = textValue(server) {
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
    }

    private static func convertDNS(_ source: String, value: JSONValue,
                                   helpers: String) -> (text: String?, notices: [Notice]) {
        guard case .object(let dns) = value, isMissingOrEmpty(dns["respect-rules"]),
              case .bool(let enabled)? = dns["follow-rules"] else { return (nil, []) }
        guard hasNonEmptyProxyServerNameserver(dns) else {
            return (nil, enabled ? [.followRulesNeedsResolver] : [])
        }
        let patch = YamlPatch(source)
        guard let map = patch.topMapping() else { return (nil, [.dnsNotConverted]) }
        let text = patch.applying(patch.write("respect-rules", yaml: enabled ? "true" : "false",
                                              renaming: "follow-rules", in: map))
        var expected = dns
        expected["respect-rules"] = .bool(enabled)
        expected["follow-rules"] = nil
        guard case .object(var after)? = parseSection("dns", text: text, helpers: helpers) else {
            return (nil, [.dnsNotConverted])
        }
        after["follow-rules"] = nil
        return after == expected ? (text, []) : (nil, [.dnsNotConverted])
    }

    /// Byte-level literal scan (all compatibility tokens are ASCII).
    /// String.contains walks Unicode scalars and is noticeably slower on
    /// a 5,000-node profile.
    private static func containsASCII<S: StringProtocol>(_ text: S, _ needle: String) -> Bool {
        let target = Array(needle.utf8)
        guard !target.isEmpty else { return true }
        var matched = 0
        let first = target[0]
        for byte in text.utf8 {
            if byte == target[matched] {
                matched += 1
                if matched == target.count { return true }
            } else {
                matched = (byte == first) ? 1 : 0
            }
        }
        return false
    }

    // MARK: Top-level section extraction

    private struct Section {
        let key: String
        let start: Int
        let end: Int
    }

    private static func topLevelKey(_ rawLine: Substring) -> String? {
        var line = rawLine
        if line.hasSuffix("\r") { line = line.dropLast() }
        guard !line.isEmpty else { return nil }
        let first = line.first!
        if first == " " || first == "\t" || first == "#" { return nil }
        if line == "---" || line == "..." { return nil }
        if first == "-" {
            let rest = line.dropFirst()
            if rest.isEmpty || rest.first == " " || rest.first == "\t" { return nil }
        }
        if first == "\"" || first == "'" {
            let quote = first
            var idx = line.index(after: line.startIndex)
            var value = ""
            var escaped = false
            while idx < line.endIndex {
                let ch = line[idx]
                if quote == "\"" {
                    if escaped {
                        value.append(ch)
                        escaped = false
                    } else if ch == "\\" {
                        escaped = true
                    } else if ch == "\"" {
                        break
                    } else {
                        value.append(ch)
                    }
                } else if ch == "'" {
                    let next = line.index(after: idx)
                    if next < line.endIndex && line[next] == "'" {
                        value.append("'")
                        idx = next
                    } else {
                        break
                    }
                } else {
                    value.append(ch)
                }
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex else { return nil }
            idx = line.index(after: idx)
            while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t") {
                idx = line.index(after: idx)
            }
            guard idx < line.endIndex && line[idx] == ":" else { return nil }
            let key = value.trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : key
        }
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == ":" {
                let next = line.index(after: idx)
                if next == line.endIndex || line[next] == " " || line[next] == "\t" {
                    let key = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                    return key.isEmpty ? nil : key
                }
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    /// The text after a top-level key's colon.
    private static func valueAfterKey(_ line: Substring) -> Substring {
        guard let first = line.first else { return "" }
        var index = line.startIndex
        if first == "\"" || first == "'" {
            index = line.index(after: index)
            while index < line.endIndex, line[index] != first { index = line.index(after: index) }
        }
        guard let colon = line[index...].firstIndex(of: ":") else { return "" }
        return line[line.index(after: colon)...]
    }

    /// Follows brackets and quotes across the lines of a flow or quoted
    /// value. A quote only opens a string where a value can start, so the
    /// apostrophe in `it's` is text, and `#` inside quotes is no comment.
    private struct ValueState {
        var depth = 0
        var quote: Character?
        /// False for plain and block values, which never span to a line that
        /// looks like a top-level key.
        var isOpen: Bool { depth > 0 || quote != nil }

        mutating func begin(_ value: Substring) {
            self = ValueState()
            // Skip an anchor or tag in front of the value.
            var rest = value.drop { $0 == " " || $0 == "\t" }
            while rest.first == "&" || rest.first == "!" {
                rest = rest.drop { $0 != " " && $0 != "\t" }.drop { $0 == " " || $0 == "\t" }
            }
            guard let first = rest.first, "[{\"'".contains(first) else { return }
            read(rest)
        }

        mutating func read(_ text: Substring) {
            var canOpen = true
            var index = text.startIndex
            while index < text.endIndex {
                let ch = text[index]
                let next = text.index(after: index)
                if let open = quote {
                    if open == "\"", ch == "\\" {
                        index = next < text.endIndex ? text.index(after: next) : next
                        continue
                    }
                    if ch == open {
                        if open == "'", next < text.endIndex, text[next] == "'" {
                            index = text.index(after: next)
                            continue
                        }
                        quote = nil
                        canOpen = false
                        // The value of the key ends with its closing quote.
                        if depth == 0 { return }
                    }
                } else {
                    switch ch {
                    case " ", "\t": canOpen = true
                    case "#" where canOpen: return
                    case "\"" where canOpen, "'" where canOpen: quote = ch
                    case "[", "{": depth += 1; canOpen = true
                    case "]", "}":
                        depth -= 1
                        canOpen = false
                        if depth <= 0 { depth = 0; return }
                    case ",", ":": canOpen = true
                    default: canOpen = false
                    }
                }
                index = next
            }
        }
    }

    private static func locateSections(_ lines: [String]) -> [Section] {
        var out: [Section] = []
        var current: (key: String, start: Int)?
        var state = ValueState()

        func close(end: Int) {
            if let current { out.append(Section(key: current.key, start: current.start, end: end)) }
        }

        for index in lines.indices {
            var line = Substring(lines[index])
            if index == 0, line.unicodeScalars.first == "\u{FEFF}" {
                line = line[line.unicodeScalars.index(after: line.startIndex)...]
            }
            if line.hasSuffix("\r") { line = line.dropLast() }
            if state.isOpen {
                state.read(line)
            } else if let key = topLevelKey(line) {
                close(end: index)
                current = (key, index)
                state.begin(valueAfterKey(line))
            }
        }
        close(end: lines.count)
        return out
    }

    private static func sectionText(_ section: Section, lines: [String]) -> String {
        lines[section.start..<section.end].joined(separator: "\n")
    }

    /// The other sections that define anchors, needed only when this one
    /// uses an alias. The rules are never read: they cannot define one.
    private static func anchorText(for section: Section, sections: [Section], lines: [String]) -> String {
        guard lines[section.start..<section.end].contains(where: { containsASCII($0, "*") }) else { return "" }
        return sections.filter { other in
            other.start != section.start && other.key != "rules"
                && lines[other.start..<other.end].contains { containsASCII($0, "&") }
        }.map { sectionText($0, lines: lines) }.joined(separator: "\n")
    }

    private static func parseSection(_ key: String, text: String, helpers: String,
                                     keepKeyOrder: Bool = false) -> JSONValue? {
        // A byte order mark in the middle of the joined text would be a key.
        let clean = text.unicodeScalars.first == "\u{FEFF}" ? String(text.unicodeScalars.dropFirst()) : text
        guard case .object(let root)? = try? YamlParser.parse(helpers + "\n" + clean + "\n", keepKeyOrder: keepKeyOrder)
        else { return nil }
        return root[key]
    }
}
