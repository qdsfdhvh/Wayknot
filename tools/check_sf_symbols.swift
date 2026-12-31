#!/usr/bin/env swift
// Validate every literal SF Symbol name in Swift sources with AppKit's NSImage.
// Usage: swift tools/check_sf_symbols.swift [repo-root]
import AppKit
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let fm = FileManager.default
let patterns = [
    try! NSRegularExpression(pattern: #"systemName:\s*"([^"]+)""#),
    try! NSRegularExpression(pattern: #"systemImage:\s*"([^"]+)""#),
]
var checked: [(name: String, file: String, line: Int)] = []
for folder in ["ConcordiOS", "PacketTunnel"] {
    let base = root.appendingPathComponent(folder)
    guard let enumerator = fm.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
    for case let url as URL in enumerator where url.pathExtension == "swift" {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
        let lines = text.components(separatedBy: .newlines)
        for (lineIndex, line) in lines.enumerated() {
            let ns = line as NSString
            for regex in patterns {
                for match in regex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                    guard match.numberOfRanges > 1 else { continue }
                    let name = ns.substring(with: match.range(at: 1))
                    checked.append((name, url.path.replacingOccurrences(of: root.path + "/", with: ""), lineIndex + 1))
                }
            }
        }
    }
}

var invalid: [(name: String, file: String, line: Int)] = []
let uniqueNames = Set(checked.map(\.name))
var cache: [String: Bool] = [:]
for name in uniqueNames {
    cache[name] = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
}
for item in checked where cache[item.name] == false {
    invalid.append(item)
}

print("Checked \(checked.count) literal SF Symbol references (\(uniqueNames.count) unique names).")
if invalid.isEmpty {
    print("All literal SF Symbol names are valid.")
    exit(0)
}
print("Invalid SF Symbol names:")
for item in invalid.sorted(by: { ($0.file, $0.line, $0.name) < ($1.file, $1.line, $1.name) }) {
    print("  \(item.file):\(item.line): \(item.name)")
}
exit(1)
