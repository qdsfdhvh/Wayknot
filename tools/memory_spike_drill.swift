import Foundation
import Darwin

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

var kept: [UnsafeMutableRawPointer] = []

func allocateOnBackgroundThread() {
    for _ in 0..<10 {
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: 100 * 1024 * 1024, alignment: 16)
        memset(ptr, 0x5A, 100 * 1024 * 1024)
        kept.append(ptr)
        Thread.sleep(forTimeInterval: 1.0)
    }
}

@inline(never)
func spinMainThread(for seconds: TimeInterval) {
    let deadline = Date().addingTimeInterval(seconds)
    var counter: UInt64 = 0
    while Date() < deadline {
        counter &+= 1
    }
    if counter == 0 { fputs("", stderr) }
}

@main
struct MemorySpikeDrill {
    static func main() {
        let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory())
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        MemorySpikeDiagnostics.configureDirectory { dir }
        MemorySpikeDiagnostics.configureContext(
            vpnStatus: { "3" }, appCoreRunning: { "否" }, bareSession: { "否" },
            vpnRunning: { false })
        MemorySpikeDiagnostics.note("演练阶段：主线程死循环 + 后台每秒分配 100 MB")
        let start = Date()
        MemorySpikeDiagnostics.start()
        let allocThread = Thread { allocateOnBackgroundThread() }
        allocThread.name = "drill.allocate"
        allocThread.start()
        spinMainThread(for: 11)
        Thread.sleep(forTimeInterval: 1.5)
        let files = MemorySpikeDiagnostics.reportFiles()
        expect(!files.isEmpty, "diagnostic report was written while main thread was spinning")
        let firstURL = files[0]
        let firstText = (try? String(contentsOf: firstURL, encoding: .utf8)) ?? ""
        expect(firstText.contains("phys_footprint"), "report has footprint")
        expect(firstText.contains("internal=") && firstText.contains("external=") && firstText.contains("compressed="), "report has VM breakdown")
        expect(firstText.contains("malloc 占用"), "report has malloc breakdown")
        expect(firstText.contains("的调用栈" ) || firstText.contains("调用栈"), "report has top stacks")
        expect(firstText.contains("App(") || firstText.contains("base=0x"), "report has image base")
        expect(firstText.contains("uuid="), "report has image UUID")
        expect(firstText.contains("drill") || firstText.contains("unnamed") || firstText.contains("com.apple"), "report has thread names")

        print("DRILL_FIRST_REPORT=\(firstURL.path)")
        print("DRILL_FIRST_TEXT_BEGIN")
        print(firstText)
        print("DRILL_FIRST_TEXT_END")
        // Retention: 25 more captures must keep newest 20, never overwrite.
        for i in 1...25 {
            _ = MemorySpikeDiagnostics.capture(reason: "retention \(i)")
        }
        let after = MemorySpikeDiagnostics.reportFiles()
        print("DRILL_RETENTION_COUNT=\(after.count)")
        expect(after.count == MemorySpikeDiagnostics.maxReports, "keep exactly 20 reports, got \(after.count)")
        let names = after.map(\.lastPathComponent)
        expect(Set(names).count == names.count, "report files unique")
        for ptr in kept { ptr.deallocate() }
        print("DRILL_OK elapsed=\(String(format: "%.1f", Date().timeIntervalSince(start)))s")
    }
}
