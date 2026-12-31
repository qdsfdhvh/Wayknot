import Foundation

/// 统一打码日志里的敏感信息（Tailscale 登录链接 / Auth Key / 订阅 token 等）。
/// 显示、写入日志文件和导出前都走这里。
enum LogRedaction {
    private static let compiledPatterns: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(pattern: String, template: String)] = [
            // 任意控制面 /a/<token> 授权链接，以及 login.tailscale.com 的其它路径。
            ("(https?://[^\\s\"'<>]*?/a/)[^\\s\"'<>),]+", "$1[已隐藏]"),
            ("(https?://login\\.tailscale\\.com/)[^\\s\"'<>),]+", "$1[已隐藏]"),
            // Tailscale auth key / API key 形态。
            ("\\btskey-[A-Za-z0-9_-]+", "[已隐藏]"),
            // JSON 里的 authKey / auth-key 字段。
            ("(\"(?:auth[-_]?key|authKey|preauth[-_]?key)\"\\s*:\\s*\")[^\"]*(\")", "$1[已隐藏]$2"),
            // 查询串 / 表单中的 token、密码等。
            ("([?&](token|secret|password|passwd|auth|auth[-_]?key|api[-_]?key|access[-_]?key|key)[=:])[^&\\s\"']*", "$1[已隐藏]"),
            // user:password@ 形式的凭据。密码不能跨过 `/`，
            // 否则 https://host:443/path@x 会把一大段正常路径打掉。
            ("(://[^/\\s:]+:)[^@/\\s]*(@)", "$1[已隐藏]$2"),
        ]
        return specs.compactMap { item in
            guard let regex = try? NSRegularExpression(pattern: item.pattern, options: [.caseInsensitive]) else { return nil }
            return (regex, item.template)
        }
    }()

    static func redact(_ text: String) -> String {
        var result = text
        for item in compiledPatterns {
            result = item.regex.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: item.template)
        }
        return result
    }

    /// Recursively redact every string inside a JSON-like value.
    static func redactValue(_ value: Any) -> Any {
        if let text = value as? String { return redact(text) }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, item) in dict { out[key] = redactValue(item) }
            return out
        }
        if let array = value as? [Any] { return array.map { redactValue($0) } }
        return value
    }
}

/// Extension log buffer that redacts once on append. Snapshot writes read
/// `entries` directly and never re-run redaction over the whole buffer.
struct RedactedLogBuffer {
    private(set) var entries: [[String: Any]] = []
    private let redact: (Any) -> Any

    init(redact: @escaping (Any) -> Any = LogRedaction.redactValue) {
        self.redact = redact
    }

    mutating func append(_ raw: [String: Any]) {
        entries.append(redact(raw) as? [String: Any] ?? raw)
    }

    mutating func removeAll() {
        entries.removeAll()
    }

    mutating func trim(max: Int) {
        if entries.count > max {
            entries.removeFirst(entries.count - max)
        }
    }

    var snapshotPayload: [String: Any] { ["entries": entries] }
}
