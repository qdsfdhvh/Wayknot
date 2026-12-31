#!/usr/bin/env python3
"""Verify log redaction covers Tailscale login URLs, auth keys and subscription secrets."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TEST = r'''import Foundation
import Darwin

@main struct RedactionTests {
    static func main() {
        let samples = [
            "[Tailscale](ts) to authenticate, visit: https://login.tailscale.com/a/abc123XYZ",
            "url=https://control.example.com/a/secret-token?x=1",
            "authKey=tskey-auth-k1234567890ABCDEF",
            #"{"auth-key":"secret-key-value"}"#,
            "https://user:pass123@example.com/sub?token=tok123&x=1",
        ]
        let redacted = samples.map { LogRedaction.redact($0) }
        precondition(!redacted[0].contains("abc123XYZ") && redacted[0].contains("[已隐藏]"), redacted[0])
        precondition(!redacted[1].contains("secret-token") && redacted[1].contains("[已隐藏]"), redacted[1])
        precondition(!redacted[2].contains("tskey-auth") && redacted[2].contains("[已隐藏]"), redacted[2])
        precondition(!redacted[3].contains("secret-key-value"), redacted[3])
        precondition(!redacted[4].contains("pass123") && !redacted[4].contains("tok123"), redacted[4])
        precondition(LogRedaction.redact("plain diagnostic text") == "plain diagnostic text")

        // Item 5: password part must not cross `/` — normal URLs with a port
        // and an @ in the path stay intact, real credentials still redact.
        let normalURL = "https://host:443/assets/logo@2x.png"
        precondition(LogRedaction.redact(normalURL) == normalURL,
                     "normal URL with port and @ path must not be redacted: \(LogRedaction.redact(normalURL))")
        let normalURL2 = "https://example.com:8443/path/@user?x=1"
        precondition(LogRedaction.redact(normalURL2) == normalURL2,
                     "normal URL path @ must stay intact: \(LogRedaction.redact(normalURL2))")
        let credURL = "https://user:pass@example.com/path/b@c"
        let credRedacted = LogRedaction.redact(credURL)
        precondition(!credRedacted.contains("pass") && credRedacted.contains("[已隐藏]"), credRedacted)
        precondition(credRedacted.contains("example.com/path/b@c"), "path after @ preserved: \(credRedacted)")

        // Item 6: log buffer redacts once on append; snapshot payload read
        // does not call the redactor again over the whole buffer.
        var redactCalls = 0
        var buffer = RedactedLogBuffer { value in
            redactCalls += 1
            return LogRedaction.redactValue(value)
        }
        buffer.append(["message": "?token=secret-one"])
        buffer.append(["message": "?token=secret-two"])
        precondition(redactCalls == 2, "each appended entry redacted once, got \(redactCalls)")
        let payload = buffer.snapshotPayload
        precondition(redactCalls == 2, "reading snapshot payload must not re-redact")
        let entries = payload["entries"] as? [[String: Any]] ?? []
        precondition(entries.count == 2, "snapshot keeps both entries")
        let first = entries[0]["message"] as? String ?? ""
        precondition(!first.contains("secret-one") && first.contains("[已隐藏]"), first)
        buffer.trim(max: 1)
        precondition(buffer.entries.count == 1 && redactCalls == 2, "trim keeps newest without re-redacting")
        // 1 万条日志：静态缓存正则，耗时与内存都要留在扩展约束内。
        let start = Date()
        for i in 0..<10000 {
            _ = LogRedaction.redact(samples[i % samples.count] + " #\(i)")
        }
        let elapsed = Date().timeIntervalSince(start)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let rssMB = Double(usage.ru_maxrss) / 1024.0 / 1024.0
        print(String(format: "BENCH: 10000 redactions in %.3fs, maxrss %.1f MB", elapsed, rssMB))
        precondition(elapsed < 3.0, "10000 redactions too slow: \(elapsed)s")
        precondition(rssMB < 50.0, "redaction test process memory exceeds extension budget: \(rssMB) MB")
        print("PASS: Tailscale login links, tskey auth keys, auth-key JSON and subscription secrets are redacted; normal URLs survive; buffer redacts once; cached regex benchmark ok")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='concord-redaction-') as temporary:
    directory = Path(temporary)
    source = directory / 'RedactionTests.swift'
    source.write_text(TEST, encoding='utf-8')
    binary = directory / 'redaction-tests'
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library',
                    str(ROOT / 'ConcordiOS/Models/LogRedaction.swift'), str(source), '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True)

    # Item 5 reverse behavior check: restore the old over-broad regex and run
    # the same behavior test; the normal URL assertion must fail.
    redaction_src = (ROOT / 'ConcordiOS/Models/LogRedaction.swift').read_text(encoding='utf-8')
    old_regex_line = r'("(://[^/\\s:]+:)[^@/\\s]*(@)", "$1[已隐藏]$2")'
    assert old_regex_line in redaction_src
    mutated = redaction_src.replace(old_regex_line, r'("(://[^/\\s:]+:)[^@\\s]*(@)", "$1[已隐藏]$2")', 1)
    mutated_file = directory / 'MutatedLogRedaction.swift'
    mutated_file.write_text(mutated, encoding='utf-8')
    mutated_binary = directory / 'mutated-redaction-tests'
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library',
                    str(mutated_file), str(source), '-o', str(mutated_binary)], check=True)
    result = subprocess.run([str(mutated_binary)], capture_output=True, text=True)
    assert result.returncode != 0, 'reverse check failed for item 5 redaction regex'
    print(f'REVERSE OK (item5 redaction regex): mutated code failed behavior tests with exit {result.returncode}')

# 反向检查：正则必须静态编译一次，扩展写日志前必须打码。
source = (ROOT / 'ConcordiOS/Models/LogRedaction.swift').read_text(encoding='utf-8')
assert 'private static let compiledPatterns' in source
assert 'NSRegularExpression(pattern:' in source
assert 'NSRegularExpression(pattern:' not in source.split('static func redact', 1)[1]
old_source = source.replace('private static let compiledPatterns', 'let patterns', 1)
assert 'private static let compiledPatterns' not in old_source
tunnel = (ROOT / 'PacketTunnel/PacketTunnelProvider.swift').read_text(encoding='utf-8')
assert 'private var logBuffer = RedactedLogBuffer()' in tunnel
assert 'logBuffer.append(entry)' in tunnel
assert 'writeSnapshot(name: "logs", data: logBuffer.snapshotPayload)' in tunnel
assert 'name == "logs" ? redactLogValue(data)' not in tunnel
assert 'logBuffer.append(redactLogValue' not in tunnel
assert r'return LogRedaction.redact(String("\(ns.localizedDescription) [' in tunnel
assert 'stage: LogRedaction.redact(stage)' in tunnel
assert 'LogRedaction.redact(step)' in tunnel
assert 'LogRedaction.redact(stage)' in tunnel
assert 'let redacted = redactLogValue(record)' in tunnel
print("PASS: regex cache source check and extension log redaction-once wiring check")
