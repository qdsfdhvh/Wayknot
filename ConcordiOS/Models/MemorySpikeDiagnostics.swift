import Foundation
import Darwin
import MachO

/// Background memory-spike diagnostics (2026-12-30 2.9 GB incident).
///
/// A dedicated background thread samples `phys_footprint` once a second,
/// independent of the main thread — so a stalled main thread cannot stop
/// the sampler. It writes a fresh, separate, privacy-safe report file
/// (no domains, network addresses or node names; stack addresses and
/// image UUIDs are kept for later symbolication) when memory grows more
/// than 150 MB in 5 s or the footprint exceeds 600 MB. Reports keep the
/// newest 20 files in the app's own container
/// (Application Support/ConcordAppCore) where devicectl can pull them.
///
/// It also carries the 800 MB insurance policy: while the VPN is running
/// and the app process passes 800 MB, an injected handler stops the
/// in-app core and clears rebuildable caches — never touching the
/// extension's VPN — and records before/after memory.
enum MemorySpikeDiagnostics {
    typealias MemorySample = (footprint: UInt64, internalBytes: UInt64,
                              externalBytes: UInt64, compressedBytes: UInt64,
                              mallocBytes: UInt64, mallocBlocks: UInt64)

    static let growthThresholdBytes: UInt64 = 150 * 1024 * 1024
    static let totalThresholdBytes: UInt64 = 600 * 1024 * 1024
    static let reliefThresholdBytes: UInt64 = 800 * 1024 * 1024
    static let maxReports = 20
    private static let reportPrefix = "memory-spike-"

    private static let lock = NSLock()
    private static var stage = "启动"
    private static var started = false
    private static var lastReportAt: Date?
    private static var lastReliefAt: Date?
    private static var sequence = 0
    private static var reliefInFlight = false
    /// Main-thread state, copied by the main thread itself. The sampler
    /// only reads this copy, so it never touches @Published values off
    /// the main thread and keeps the last known state during a stall.
    private struct Context { var vpn = "未知"; var core = "未知"; var bare = "未知"; var vpnRunning = false }
    private static var context = Context()
    private static var contextReader: (() -> Context)?
    private static var contextRefreshPending = false
    /// Set at launch: stop the in-app core + clear rebuildable caches and
    /// return the recorded before/after detail. Runs on the MainActor.
    private static var reliefHandler: (@MainActor () async -> String?)?
    /// Injectable report directory (tests/drill); defaults to the app home.
    private static var directoryProvider: () -> URL? = {
        MemorySpikeDiagnostics.defaultDirectory()
    }

    static func configureContext(vpnStatus: @escaping () -> String,
                                 appCoreRunning: @escaping () -> String,
                                 bareSession: @escaping () -> String,
                                 vpnRunning: @escaping () -> Bool) {
        lock.lock()
        contextReader = {
            Context(vpn: vpnStatus(), core: appCoreRunning(), bare: bareSession(), vpnRunning: vpnRunning())
        }
        lock.unlock()
    }

    private static func requestContextRefresh() {
        lock.lock()
        guard !contextRefreshPending, let reader = contextReader else { lock.unlock(); return }
        contextRefreshPending = true
        lock.unlock()
        DispatchQueue.main.async {
            let value = reader()
            lock.lock(); context = value; contextRefreshPending = false; lock.unlock()
        }
    }

    private static func currentContext() -> Context {
        lock.lock(); defer { lock.unlock() }; return context
    }

    static func configureRelief(_ handler: @escaping @MainActor () async -> String?) {
        lock.lock(); reliefHandler = handler; lock.unlock()
    }

    static func configureDirectory(_ provider: @escaping () -> URL?) {
        lock.lock(); directoryProvider = provider; lock.unlock()
    }

    static func note(_ value: String) {
        lock.lock(); stage = value; lock.unlock()
    }

    private static func currentStage() -> String {
        lock.lock(); defer { lock.unlock() }; return stage
    }

    static func defaultDirectory() -> URL? {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("ConcordAppCore", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Sampling thread

    /// Starts the once-per-second background sampler. Idempotent; never
    /// hops to the main thread, so it keeps running while the UI is stuck.
    static func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        Thread.detachNewThread {
            Thread.current.name = "concord.memory-spike"
            runLoop()
        }
    }

    private static func runLoop() {
        var samples: [(Date, UInt64)] = []
        while true {
            let sampleStart = Date()
            requestContextRefresh()
            guard let mem = sampleMemory() else {
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            let now = Date()
            samples.append((now, mem.footprint))
            samples.removeAll { now.timeIntervalSince($0.0) > 5.0 }
            let minimum = samples.map(\.1).min() ?? mem.footprint
            let growth = mem.footprint > minimum ? mem.footprint - minimum : 0
            let spike = growth > growthThresholdBytes
            let heavy = mem.footprint > totalThresholdBytes
            if spike || heavy {
                lock.lock()
                let due = lastReportAt.map { now.timeIntervalSince($0) >= 15 } ?? true
                if due { lastReportAt = now }
                lock.unlock()
                if due {
                    let reason = spike
                        ? String(format: "5 秒内上涨 %.0f MB", Double(growth) / 1_048_576)
                        : String(format: "总量 %.0f MB 超过 600 MB", Double(mem.footprint) / 1_048_576)
                    _ = capture(reason: reason, memory: mem)
                }
            }
            if MemorySpikePolicy.shouldRelieve(footprint: mem.footprint, vpnRunning: currentContext().vpnRunning) {
                triggerReliefIfNeeded(before: mem.footprint)
            }
            // Keep the cadence near 1 s without accumulating drift.
            let elapsed = Date().timeIntervalSince(sampleStart)
            if elapsed < 1 { Thread.sleep(forTimeInterval: 1 - elapsed) }
        }
    }

    // MARK: - Memory measurement

    static func sampleMemory() -> MemorySample? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        var mallocStats = malloc_statistics_t()
        malloc_zone_statistics(malloc_default_zone(), &mallocStats)
        return (UInt64(info.phys_footprint),
                UInt64(info.internal), UInt64(info.external), UInt64(info.compressed),
                UInt64(mallocStats.size_in_use), UInt64(mallocStats.blocks_in_use))
    }

    static func currentFootprintBytes() -> UInt64? {
        sampleMemory()?.footprint
    }

    // MARK: - Report capture

    /// Captures one complete report now and writes it as a new numbered
    /// file. Returns the URL written. Safe to call off the main thread.
    @discardableResult
    static func capture(reason: String, memory: MemorySample? = nil, detail: String? = nil) -> URL? {
        let now = Date()
        let mem = memory ?? sampleMemory()
        guard let dir = directoryProvider() else { return nil }
        let stageText = currentStage()
        let state = currentContext()
        let vpnText = state.vpn, coreText = state.core, bareText = state.bare
        lock.lock()
        sequence += 1
        let seq = sequence
        lock.unlock()

        var lines: [String] = []
        lines.append("== 应用内存诊断 ==")
        lines.append("时间：\(timestamp(now))")
        lines.append("原因：\(reason)")
        lines.append("阶段：\(stageText)")
        lines.append("VPN 状态：\(vpnText)")
        lines.append("应用内核心是否运行：\(coreText)；裸会话：\(bareText)")
        if let mem {
            let nonMalloc = mem.footprint > mem.mallocBytes ? mem.footprint - mem.mallocBytes : 0
            lines.append(String(format: "内存：phys_footprint=%.1f MB internal=%.1f MB external=%.1f MB compressed=%.1f MB",
                                Double(mem.footprint) / 1_048_576,
                                Double(mem.internalBytes) / 1_048_576,
                                Double(mem.externalBytes) / 1_048_576,
                                Double(mem.compressedBytes) / 1_048_576))
            lines.append(String(format: "malloc 占用=%.1f MB（%llu 块）；其他（非 malloc）≈%.1f MB",
                                Double(mem.mallocBytes) / 1_048_576,
                                mem.mallocBlocks,
                                Double(nonMalloc) / 1_048_576))
        }
        if let detail, !detail.isEmpty {
            lines.append("保险措施：\(detail)")
        }
        lines.append("镜像：")
        for image in imageInfo() {
            lines.append("  \(image.name) base=0x\(String(image.base, radix: 16)) uuid=\(image.uuid)")
        }
        // Two per-thread CPU snapshots ~200 ms apart give each thread's
        // CPU share; capture works while the main thread is stuck.
        let first = snapshotThreadTable()
        Thread.sleep(forTimeInterval: 0.2)
        let second = snapshotThreadTable()
        let merged = mergeThreadCPU(first: first, second: second, interval: 0.2)
        lines.append("线程（名称与 CPU）：")
        for t in merged {
            lines.append(String(format: "  #%llu %@ CPU %.0f%%", t.tid, t.name, t.percent))
        }
        let top = merged.sorted { $0.percent > $1.percent }.prefix(3)
        lines.append("最热线程调用栈（地址可用镜像 base + UUID 符号化）：")
        for t in top {
            lines.append(String(format: "  -- #%llu %@ CPU %.0f%%", t.tid, t.name, t.percent))
            let frames = sampleStack(tid: t.tid)
            if frames.isEmpty {
                lines.append("    （无法采样）")
            } else {
                for (i, address) in frames.enumerated() {
                    lines.append("    #\(i) 0x\(String(address, radix: 16))")
                }
            }
        }
        let text = lines.joined(separator: "\n") + "\n"
        let name = reportPrefix + filenameStamp(now) + String(format: "-%03d", seq) + ".txt"
        let url = dir.appendingPathComponent(name)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        pruneReports(in: dir)
        return url
    }

    private struct ThreadCPU {
        let tid: UInt64
        let name: String
        let percent: Double
    }

    private static func snapshotThreadTable() -> [(tid: UInt64, usec: UInt64, name: String)] {
        let capacity = 64 * 256
        var buffer = [CChar](repeating: 0, count: capacity)
        let written = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return 0 }
            return concord_snapshot_thread_table(mach_task_self_, base, Int32(capacity))
        }
        guard written > 0 else { return [] }
        let text = String(cString: buffer)
        var out: [(tid: UInt64, usec: UInt64, name: String)] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let tid = UInt64(parts[0]), let usec = UInt64(parts[1]) else { continue }
            out.append((tid, usec, String(parts[2])))
        }
        return out
    }

    private static func mergeThreadCPU(first: [(tid: UInt64, usec: UInt64, name: String)],
                                       second: [(tid: UInt64, usec: UInt64, name: String)],
                                       interval: TimeInterval) -> [ThreadCPU] {
        var baseline: [UInt64: UInt64] = [:]
        for t in first { baseline[t.tid] = t.usec }
        return second.map { t in
            let delta = baseline[t.tid].map { t.usec > $0 ? t.usec - $0 : 0 } ?? 0
            let pct = interval > 0 ? Double(delta) / 1_000_000 / interval * 100 : 0
            return ThreadCPU(tid: t.tid, name: t.name, percent: pct)
        }
    }

    private static func sampleStack(tid: UInt64, maxFrames: Int = 10) -> [UInt64] {
        var buffer = [UInt64](repeating: 0, count: maxFrames)
        let count = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let base = ptr.baseAddress else { return 0 }
            return concord_sample_thread_stack(mach_task_self_, tid, base, Int32(maxFrames))
        }
        guard count > 0 else { return [] }
        return Array(buffer.prefix(Int(count)))
    }

    // MARK: - Images (load address + UUID)

    private struct ImageInfo {
        let name: String
        let base: UInt64
        let uuid: String
    }

    private static func imageInfo() -> [ImageInfo] {
        var results: [ImageInfo] = []
        let executable = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let count = _dyld_image_count()
        for index in 0..<count {
            guard let cName = _dyld_get_image_name(index), let header = _dyld_get_image_header(index) else { continue }
            let path = String(cString: cName)
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let isApp = (index == 0) || (executable != nil && resolved == executable!)
            let baseName = URL(fileURLWithPath: path).lastPathComponent
            let isConcord = baseName.contains("ConcordCore")
            guard isApp || isConcord else { continue }
            let uuid = machUUID(UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self))
            let base = UInt64(UInt(bitPattern: UnsafeRawPointer(header)))
            results.append(ImageInfo(name: isApp ? "App(\(baseName))" : baseName, base: base, uuid: uuid))
        }
        return results
    }

    private static func machUUID(_ header: UnsafePointer<mach_header_64>) -> String {
        let ncmds = Int(header.pointee.ncmds)
        var cursor = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<ncmds {
            let cmd = cursor.assumingMemoryBound(to: load_command.self)
            if cmd.pointee.cmd == UInt32(LC_UUID) {
                let uuidCmd = cursor.assumingMemoryBound(to: uuid_command.self)
                var bytes = uuidCmd.pointee.uuid
                let uuid = withUnsafeBytes(of: &bytes) { raw in
                    UUID(uuid: raw.bindMemory(to: uuid_t.self).first!)
                }
                return uuid.uuidString
            }
            let cmdsize = Int(cmd.pointee.cmdsize)
            guard cmdsize > 0 else { break }
            cursor = cursor.advanced(by: cmdsize)
        }
        return "未知"
    }

    // MARK: - Retention (keep newest 20, never overwrite each other)

    static func reportFiles() -> [URL] {
        lock.lock()
        let dir = directoryProvider()
        lock.unlock()
        guard let dir else { return [] }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return urls.filter { $0.lastPathComponent.hasPrefix(reportPrefix) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private static func pruneReports(in dir: URL) {
        let files = reportFiles()
        guard files.count > maxReports else { return }
        for url in files.suffix(files.count - maxReports) {
            try? FileManager.default.removeItem(at: url)
        }
        _ = dir
    }

    static func lastText() -> String? {
        let files = reportFiles()
        guard !files.isEmpty else { return nil }
        let newest = Array(files.prefix(3))
        let parts = newest.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    // MARK: - 800 MB insurance (never touches the extension VPN)

    private static func triggerReliefIfNeeded(before: UInt64) {
        lock.lock()
        let vpnRunning = context.vpnRunning // lock already held
        let handler = reliefHandler
        let due = lastReliefAt.map { Date().timeIntervalSince($0) >= 60 } ?? true
        if !vpnRunning || handler == nil || reliefInFlight || !due {
            lock.unlock()
            return
        }
        lastReliefAt = Date()
        reliefInFlight = true
        lock.unlock()
        let stamp = timestamp(Date())
        Task { @MainActor in
            let detail = await handler?()
            MemorySpikeDiagnostics.finishRelief(before: before, detail: detail, stamp: stamp)
        }
    }

    private static func finishRelief(before: UInt64, detail: String?, stamp: String) {
        let after = currentFootprintBytes() ?? 0
        let text = "停前 \(String(format: "%.1f MB", Double(before) / 1_048_576)) → 停后 \(String(format: "%.1f MB", Double(after) / 1_048_576))；\(detail ?? "已完成")"
        _ = capture(reason: "保险措施：进程超过 800 MB 且 VPN 运行中", detail: "\(stamp) \(text)")
        lock.lock(); reliefInFlight = false; lock.unlock()
    }

    /// Pure threshold policy exposed for tests.
    static func shouldRelieve(footprint: UInt64, vpnRunning: Bool) -> Bool {
        MemorySpikePolicy.shouldRelieve(footprint: footprint, vpnRunning: vpnRunning)
    }

    // MARK: - Formatting

    private static func timestamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: date)
    }

    private static func filenameStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: date)
    }
}
