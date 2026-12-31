import Foundation

/// Finds the fields of a mapping inside YAML text and rewrites single fields
/// without touching any other byte. It understands the block and flow styles
/// profiles use; for anything else it returns nil and the caller leaves the
/// text alone. It does not validate: callers parse the text before and after.
struct YamlPatch {
    struct Edit {
        let range: Range<Int>
        let text: String
    }

    struct Entry {
        let key: String
        let keyRange: Range<Int>
        /// The value, without surrounding blanks and comments. Empty for a
        /// missing value or one that starts on a following line.
        let value: Range<Int>
        /// First byte after the entry; for block style after its last line.
        let end: Int
        /// The value is a mapping, list or text on the following lines.
        let hasNestedLines: Bool
    }

    struct Mapping {
        /// The column of the keys, nil for flow style.
        let column: Int?
        /// Flow style: the byte after "{".
        let open: Int
        let entries: [Entry]
        /// Other places may refer to it, so a change here changes them too.
        let isAnchored: Bool

        subscript(key: String) -> Entry? { entries.first { $0.key == key } }
    }

    private let bytes: [UInt8]
    private let newline: String

    init(_ text: String) {
        bytes = Array(text.utf8)
        newline = bytes.contains(0x0D) ? "\r\n" : "\n"
    }

    func applying(_ edits: [Edit]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + edits.count * 24)
        var position = 0
        for edit in edits.enumerated().sorted(by: {
            ($0.element.range.lowerBound, $0.offset) < ($1.element.range.lowerBound, $1.offset)
        }).map(\.element) {
            out += bytes[position..<edit.range.lowerBound]
            out += Array(edit.text.utf8)
            position = edit.range.upperBound
        }
        out += bytes[position...]
        return String(decoding: out, as: UTF8.self)
    }

    static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00...0x1F, 0x7F: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    // MARK: Reading values

    /// A field's value as quoted text, exactly as written: `0123456` and
    /// `1e5` stay those characters. nil when it cannot be moved safely.
    func scalar(_ key: String, in map: Mapping, parsed: JSONValue?) -> (yaml: String, value: JSONValue)? {
        if let entry = map[key], let first = bytes[entry.value].first {
            let raw = text(entry.value)
            switch first {
            case UInt8(ascii: "\""), UInt8(ascii: "'"):
                guard case .string? = parsed, !raw.contains("\n") else { return nil }
                return (raw, parsed!)
            case UInt8(ascii: "*"):
                break
            case UInt8(ascii: "&"), UInt8(ascii: "!"), UInt8(ascii: "|"), UInt8(ascii: ">"),
                 UInt8(ascii: "{"), UInt8(ascii: "["):
                return nil
            default:
                guard !entry.hasNestedLines, !raw.contains("\n") else { return nil }
                return (Self.quote(raw), .string(raw))
            }
        } else if map[key] != nil {
            return nil
        }
        // Referred to or merged from elsewhere: the original spelling is not
        // here, so only text is safe.
        guard case .string(let value)? = parsed else { return nil }
        return (Self.quote(value), .string(value))
    }

    /// A mapping's value in flow style.
    func flowText(_ key: String, in map: Mapping, parsed: [String: JSONValue]) -> String? {
        if let entry = map[key], bytes[entry.value].first == UInt8(ascii: "{") {
            let raw = text(entry.value)
            // A comment or line break inside depends on its indentation.
            return raw.contains("\n") || raw.contains("&") ? nil : raw
        }
        guard let entry = map[key], let nested = mapping(of: entry, in: map),
              nested.entries.count == parsed.count else { return nil }
        var parts: [String] = []
        for child in nested.entries {
            guard let value = scalar(child.key, in: nested, parsed: parsed[child.key]) else { return nil }
            // Unchanged type: numbers and booleans keep their plain spelling.
            let isText: Bool
            if case .string? = parsed[child.key] { isText = true } else { isText = false }
            parts.append(Self.quote(child.key) + ": " + (isText ? value.yaml : text(child.value)))
        }
        return "{" + parts.joined(separator: ", ") + "}"
    }

    /// `key:`, `key: {}` or `key: null`.
    func isBlank(_ entry: Entry) -> Bool {
        !entry.hasNestedLines && ["", "~", "null", "{}"].contains(text(entry.value))
    }

    // MARK: Writing

    /// Sets one field. `renaming` is the field the value comes from: when the
    /// new field is not there yet, that one is renamed in place.
    func write(_ key: String, yaml: String, renaming source: String?, in map: Mapping) -> [Edit] {
        if let entry = map[key] {
            let spaced = entry.value.isEmpty ? " " + yaml : yaml
            return [Edit(range: entry.value, text: spaced)]
        }
        if let source, let entry = map[source], !entry.value.isEmpty {
            let first = bytes[entry.keyRange.lowerBound]
            let mark = first == UInt8(ascii: "\"") || first == UInt8(ascii: "'") ? String(UnicodeScalar(first)) : ""
            return [Edit(range: entry.keyRange, text: mark + key + mark), Edit(range: entry.value, text: yaml)]
        }
        guard let column = map.column else {
            let text = "\(key): \(yaml)" + (map.entries.isEmpty ? "" : ", ")
            return [Edit(range: map.open..<map.open, text: text)]
        }
        let end = map.entries[0].end
        let line = String(repeating: " ", count: column) + "\(key): \(yaml)"
        let startsLine = end == 0 || bytes[end - 1] == UInt8(ascii: "\n")
        return [Edit(range: end..<end, text: startsLine ? line + newline : newline + line)]
    }

    // MARK: Finding mappings

    /// The mapping that is the value of the section's own key.
    func topMapping() -> Mapping? {
        guard let start = sectionValue() else { return nil }
        if start.position < start.lineEnd {
            return bytes[start.position] == UInt8(ascii: "{") ? flowMapping(at: start.position, anchored: start.anchored) : nil
        }
        guard let line = contentLine(from: start.nextLine) else { return nil }
        return blockMapping(at: line.content, column: line.content - line.start, anchored: start.anchored)
    }

    /// The mappings in the section's list, by position; an item that is not
    /// one (an alias, say) is nil. nil when the list cannot be followed.
    func sequenceOfMappings(count: Int) -> [Mapping?]? {
        guard let start = sectionValue() else { return nil }
        var out: [Mapping?] = []
        if start.position < start.lineEnd {
            guard bytes[start.position] == UInt8(ascii: "[") else { return nil }
            var position = start.position + 1
            while true {
                position = skipFlowSpace(position)
                guard position < bytes.count else { return nil }
                if bytes[position] == UInt8(ascii: "]") { break }
                if bytes[position] == UInt8(ascii: ",") { position += 1; continue }
                let (value, anchored) = skipProperties(position)
                out.append(byte(value) == UInt8(ascii: "{") ? flowMapping(at: value, anchored: anchored) : nil)
                guard let end = flowValueEnd(value), end > position else { return nil }
                position = end
            }
        } else {
            guard var line = contentLine(from: start.nextLine) else { return nil }
            let column = line.content - line.start
            while true {
                guard line.content - line.start == column, isDash(line.content) else { return nil }
                out.append(blockItem(line))
                var next = contentLine(from: line.next)
                while let candidate = next, candidate.content - candidate.start > column {
                    next = contentLine(from: candidate.next)
                }
                guard let following = next else { break }
                line = following
            }
        }
        return out.count == count ? out : nil
    }

    /// The mapping a field holds.
    func mapping(of entry: Entry, in map: Mapping) -> Mapping? {
        if let first = bytes[entry.value].first {
            return first == UInt8(ascii: "{") ? flowMapping(at: entry.value.lowerBound, anchored: false) : nil
        }
        guard entry.hasNestedLines, let line = contentLine(from: lineEnd(entry.keyRange.upperBound) + 1),
              !isDash(line.content) else { return nil }
        return blockMapping(at: line.content, column: line.content - line.start, anchored: false)
    }

    // MARK: Scanning

    private struct Line {
        let start: Int
        let content: Int
        let next: Int
    }

    private func byte(_ position: Int) -> UInt8? { position < bytes.count ? bytes[position] : nil }

    private func text(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

    private func isBlank(_ value: UInt8) -> Bool { value == 0x20 || value == 0x09 || value == 0x0D }

    private func lineEnd(_ position: Int) -> Int {
        var end = position
        while end < bytes.count, bytes[end] != 0x0A { end += 1 }
        return end
    }

    /// The next line that is not empty or a comment.
    private func contentLine(from start: Int) -> Line? {
        var start = start
        while start < bytes.count {
            let end = lineEnd(start)
            var content = start
            while content < end, isBlank(bytes[content]) { content += 1 }
            if content < end, bytes[content] != UInt8(ascii: "#") {
                return Line(start: start, content: content, next: min(end + 1, bytes.count))
            }
            start = end + 1
        }
        return nil
    }

    private func isDash(_ position: Int) -> Bool {
        guard bytes[position] == UInt8(ascii: "-") else { return false }
        guard let next = byte(position + 1) else { return true }
        return isBlank(next) || next == 0x0A
    }

    /// Where the section's value starts on its first line; `position` equals
    /// `lineEnd` when it starts on a following line.
    private func sectionValue() -> (position: Int, lineEnd: Int, nextLine: Int, anchored: Bool)? {
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        guard let key = key(at: start, inFlow: false) else { return nil }
        let end = lineEnd(key.afterColon)
        let (position, anchored) = skipProperties(skipBlanks(key.afterColon, end))
        let isEmpty = position >= end || bytes[position] == UInt8(ascii: "#")
        return (isEmpty ? end : position, end, end + 1, anchored)
    }

    private func skipBlanks(_ position: Int, _ end: Int) -> Int {
        var position = position
        while position < end, isBlank(bytes[position]) { position += 1 }
        return position
    }

    /// Skips anchors (`&name`); tags are left for the caller to refuse.
    private func skipProperties(_ position: Int) -> (Int, Bool) {
        var position = position
        var anchored = false
        while byte(position) == UInt8(ascii: "&") {
            anchored = true
            while let value = byte(position), !isBlank(value), value != 0x0A { position += 1 }
            position = skipBlanks(position, bytes.count)
        }
        return (position, anchored)
    }

    private func blockItem(_ line: Line) -> Mapping? {
        let end = lineEnd(line.content)
        let (position, anchored) = skipProperties(skipBlanks(line.content + 1, end))
        if position >= end || bytes[position] == UInt8(ascii: "#") {
            guard let next = contentLine(from: line.next),
                  next.content - next.start > line.content - line.start, !isDash(next.content) else { return nil }
            return blockMapping(at: next.content, column: next.content - next.start, anchored: anchored)
        }
        if bytes[position] == UInt8(ascii: "{") { return flowMapping(at: position, anchored: anchored) }
        // `- &name key: value` anchors the key, not the node.
        if anchored { return nil }
        return blockMapping(at: position, column: position - line.start, anchored: false)
    }

    private func key(at position: Int, inFlow: Bool) -> (name: String, range: Range<Int>, afterColon: Int)? {
        guard let first = byte(position) else { return nil }
        if first == UInt8(ascii: "\"") || first == UInt8(ascii: "'") {
            guard let end = quotedEnd(position) else { return nil }
            let colon = skipBlanks(end, bytes.count)
            guard byte(colon) == UInt8(ascii: ":") else { return nil }
            return (text(position + 1..<end - 1), position..<end, colon + 1)
        }
        // Complex keys, aliases, tags and anchors in front of a key.
        guard !"?*&![]{}|>%@`".utf8.contains(first) else { return nil }
        var index = position
        while let value = byte(index), value != 0x0A {
            if value == UInt8(ascii: ":") {
                let next = byte(index + 1)
                if next == nil || isBlank(next!) || next == 0x0A || (inFlow && ",[]{}".utf8.contains(next!)) {
                    var end = index
                    while end > position, isBlank(bytes[end - 1]) { end -= 1 }
                    return (text(position..<end), position..<end, index + 1)
                }
            }
            if inFlow, ",[]{}".utf8.contains(value) { return nil }
            index += 1
        }
        return nil
    }

    /// The byte after a quoted string that starts at `position`.
    private func quotedEnd(_ position: Int) -> Int? {
        let mark = bytes[position]
        var index = position + 1
        while index < bytes.count {
            if mark == UInt8(ascii: "\""), bytes[index] == UInt8(ascii: "\\") { index += 2; continue }
            if bytes[index] == mark {
                if mark == UInt8(ascii: "'"), byte(index + 1) == mark { index += 2; continue }
                return index + 1
            }
            index += 1
        }
        return nil
    }

    private func blockMapping(at position: Int, column: Int, anchored: Bool) -> Mapping? {
        var entries: [Entry] = []
        var position = position
        while true {
            guard let key = key(at: position, inFlow: false) else { return nil }
            let end = lineEnd(key.afterColon)
            let start = skipBlanks(key.afterColon, end)
            var value = start..<start
            var after = min(end + 1, bytes.count)
            var isOneLine = false
            if start < end, bytes[start] != UInt8(ascii: "#") {
                let first = bytes[start]
                if first == UInt8(ascii: "\"") || first == UInt8(ascii: "'")
                    || first == UInt8(ascii: "{") || first == UInt8(ascii: "[") {
                    guard let close = flowValueEnd(start) else { return nil }
                    value = start..<close
                    after = min(lineEnd(close) + 1, bytes.count)
                    isOneLine = true
                } else {
                    value = start..<plainEnd(start, end)
                }
            } else {
                value = key.afterColon..<key.afterColon
            }
            // Everything indented deeper belongs to this value; so does a
            // list at the same column.
            var nested = false
            var next = contentLine(from: after)
            while let line = next {
                let lineColumn = line.content - line.start
                guard lineColumn > column || (lineColumn == column && value.isEmpty && isDash(line.content)) else { break }
                if isOneLine { return nil }
                nested = true
                after = line.next
                next = contentLine(from: line.next)
            }
            entries.append(Entry(key: key.name, keyRange: key.range, value: value, end: after, hasNestedLines: nested))
            guard let line = next, line.content - line.start == column, !isDash(line.content) else { break }
            position = line.content
        }
        return Mapping(column: column, open: 0, entries: entries, isAnchored: anchored)
    }

    /// The end of a plain value on one line: before a comment and blanks.
    private func plainEnd(_ start: Int, _ lineEnd: Int) -> Int {
        var end = start
        while end < lineEnd {
            if bytes[end] == UInt8(ascii: "#"), end > start, isBlank(bytes[end - 1]) { break }
            end += 1
        }
        while end > start, isBlank(bytes[end - 1]) { end -= 1 }
        return end
    }

    private func flowMapping(at position: Int, anchored: Bool) -> Mapping? {
        var entries: [Entry] = []
        var index = position + 1
        while true {
            index = skipFlowSpace(index)
            guard let current = byte(index) else { return nil }
            if current == UInt8(ascii: "}") { break }
            if current == UInt8(ascii: ",") { index += 1; continue }
            guard let key = key(at: index, inFlow: true) else { return nil }
            let start = skipFlowSpace(key.afterColon)
            guard let end = flowValueEnd(start) else { return nil }
            entries.append(Entry(key: key.name, keyRange: key.range,
                                 value: end > start ? start..<end : key.afterColon..<key.afterColon,
                                 end: end, hasNestedLines: false))
            index = end
        }
        return Mapping(column: nil, open: position + 1, entries: entries, isAnchored: anchored)
    }

    /// Blanks, line breaks and comments between flow tokens.
    private func skipFlowSpace(_ position: Int) -> Int {
        var index = position
        while let value = byte(index) {
            if isBlank(value) || value == 0x0A { index += 1; continue }
            if value == UInt8(ascii: "#"), index == 0 || isBlank(bytes[index - 1]) || bytes[index - 1] == 0x0A {
                index = lineEnd(index)
                continue
            }
            break
        }
        return index
    }

    /// The end of the value at `position` inside a flow collection, or of a
    /// quoted string or collection in a block one.
    private func flowValueEnd(_ position: Int) -> Int? {
        guard let first = byte(position) else { return nil }
        if first == UInt8(ascii: "\"") || first == UInt8(ascii: "'") { return quotedEnd(position) }
        if first == UInt8(ascii: "{") || first == UInt8(ascii: "[") {
            var depth = 0
            var index = position
            var canOpenQuote = true
            while index < bytes.count {
                let value = bytes[index]
                switch value {
                case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; canOpenQuote = true
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    canOpenQuote = false
                    if depth == 0 { return index + 1 }
                case UInt8(ascii: ","), UInt8(ascii: ":"), 0x20, 0x09, 0x0D, 0x0A: canOpenQuote = true
                case UInt8(ascii: "\"") where canOpenQuote, UInt8(ascii: "'") where canOpenQuote:
                    guard let end = quotedEnd(index) else { return nil }
                    index = end
                    canOpenQuote = false
                    continue
                case UInt8(ascii: "#") where canOpenQuote && isSpaceBefore(index):
                    index = lineEnd(index)
                    continue
                default: canOpenQuote = false
                }
                index += 1
            }
            return nil
        }
        var end = position
        while let value = byte(end), !",{}[]\n".utf8.contains(value) {
            if value == UInt8(ascii: "#"), isSpaceBefore(end) { break }
            if value == UInt8(ascii: ":"), let next = byte(end + 1), isBlank(next) { return nil }
            end += 1
        }
        while end > position, isBlank(bytes[end - 1]) { end -= 1 }
        // Plain text that goes on in the next line.
        let following = skipFlowSpace(end)
        guard let next = byte(following), ",}]".utf8.contains(next) else { return nil }
        return end
    }

    private func isSpaceBefore(_ position: Int) -> Bool {
        position == 0 || isBlank(bytes[position - 1]) || bytes[position - 1] == 0x0A
    }
}
