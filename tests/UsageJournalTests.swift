import Foundation
import SQLite3

func require(_ condition: Bool, _ message: String = "", file: StaticString = #file, line: UInt = #line) { precondition(condition, message, file: file, line: line) }

enum TestFailure: Error { case expected }

actor BatchSource {
    var batches: [ConcordUsageBatch]
    var calls = 0
    var acknowledgments: [UInt64] = []
    var failNextAck = false

    init(_ batches: [ConcordUsageBatch], failNextAck: Bool = false) {
        self.batches = batches
        self.failNextAck = failNextAck
    }

    func take() -> ConcordUsageBatch {
        calls += 1
        return batches.first ?? ConcordUsageBatch(id: 0, entries: [])
    }

    func ack(_ id: UInt64) throws {
        if failNextAck { failNextAck = false; throw TestFailure.expected }
        acknowledgments.append(id)
        if batches.first?.id == id { batches.removeFirst() }
    }
}

actor TestLatch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}


func makeHotJournal(at target: URL, slot: Int64) throws -> Bool {
    let directory = target.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let script = """
import sqlite3, os, sys
path = sys.argv[1]
slot = int(sys.argv[2])
db = sqlite3.connect(path, isolation_level=None)
db.execute("PRAGMA journal_mode=DELETE")
db.execute("PRAGMA synchronous=FULL")
db.execute("PRAGMA cache_size=1")
db.execute("CREATE TABLE entries (identity TEXT PRIMARY KEY, slot INTEGER NOT NULL, app TEXT NOT NULL, domain TEXT NOT NULL, host TEXT NOT NULL, node TEXT NOT NULL, direct INTEGER NOT NULL, up INTEGER NOT NULL, down INTEGER NOT NULL)")
for i in range(120):
    db.execute("INSERT INTO entries VALUES (?,?,?,?,?,?,?,?,?)", (f"id{i}", slot + i, f"app{i}", "example.com", "host", "node", 0, 10, 20))
db.execute("BEGIN IMMEDIATE")
for i in range(120):
    db.execute("UPDATE entries SET up = up + 1, app = app || '-changed' WHERE identity = ?", (f"id{i}",))
os._exit(0)
"""
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", "-c", script, target.path, String(slot)]
    try process.run()
    process.waitUntilExit()
    let journalPath = target.path + "-journal"
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: journalPath),
          let size = attrs[.size] as? NSNumber, size.intValue > 0 else { return false }
    return true
}

@main
struct UsageJournalTests {
    /// Ranking, its detail list, search and the CSV show an address whole.
    static func addresses() {
        func entry(_ host: String, _ domain: String, _ bytes: Int64) -> ConcordUsageEntry {
            ConcordUsageEntry(slot: 1000, app: "", domain: domain, host: host, node: "n", direct: true, up: bytes, down: 0)
        }
        let rows = [entry("100.64.1.7", "1.7", 1), entry("100.65.1.7:443", "1.7", 2), entry("[2001:db8::7]:443", "7]:443", 4),
                    entry("2001:db8::7", "db8::7", 8), entry("www.example.com", "example.com", 16)]
        let query = UsageHistoryQuery()
        let summary = query.summarize(rows, now: Date(timeIntervalSince1970: 1))
        require(summary.groups.map { $0.0 } == ["example.com", "2001:db8::7", "100.65.1.7", "100.64.1.7"], "ranking: \(summary.groups)")
        require(summary.groups[1].1 == 12, "one address, with and without a port")
        require(rows.filter { query.category($0) == "100.64.1.7" }.count == 1, "details of one address")
        let lines = UsageJournal.csv(rows).components(separatedBy: "\r\n")
        require(lines[1].contains("\"100.64.1.7\",\"100.64.1.7\"") && lines[3].contains("\"2001:db8::7\",\"[2001:db8::7]:443\""), "CSV: \(lines)")
        for name in ["", "example.com", "nas:5000", "1.example.com", "cafe.example", "1.2.3", "a:b"] {
            require(UsageJournal.address(in: name) == nil, "\(name) is no address")
        }
    }

    static func main() async throws {
        addresses()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = UsageJournal.directory(in: home)
        let now = Date()
        let slot = Int64(now.timeIntervalSince1970 * 1000)
        let row = ConcordUsageEntry(slot: slot, app: "应用|a", domain: "example.com", host: "www.example.com", node: "节点|b", direct: false, up: 100, down: 200)
        let first = ConcordUsageBatch(id: 10, entries: [row])
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        precondition(UsageRecordingSettings.load(in: home).enabled)
        try UsageRecordingSettings(enabled: false).save(in: home)
        precondition(!UsageRecordingSettings.load(in: home).enabled)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let queryNow = Date(timeIntervalSince1970: 1_800_100_000)
        var current = row
        current.slot = Int64(queryNow.timeIntervalSince1970 * 1000)
        var old = current
        old.slot -= 100 * 86_400_000
        var direct = current
        direct.direct = true
        direct.host = "direct.example"
        let totals = UsageHistoryQuery().summarize([current, old, direct], now: queryNow, calendar: utc)
        precondition(totals.entries.count == 2 && totals.up == 200 && totals.down == 400)
        precondition(totals.proxy == 300 && totals.direct == 300 && totals.groups.count == 1)
        // 旧记录里的应用字段被忽略：不参与搜索，也不拆开同一个网站。
        let legacyAppSearch = UsageHistoryQuery(days: 7, dimension: "域名", text: "应用|a", direction: "全部")
            .summarize([current], now: queryNow, calendar: utc)
        precondition(legacyAppSearch.entries.isEmpty, "old app field must not match search")
        var otherApp = current
        otherApp.app = "另一个旧应用"
        let appIgnored = UsageHistoryQuery(days: 7, dimension: "域名", text: "", direction: "全部")
            .summarize([current, otherApp], now: queryNow, calendar: utc)
        precondition(appIgnored.groups.count == 1 && appIgnored.groups.first?.0 == "example.com" && appIgnored.groups.first?.1 == 600,
                     "old app field must not split a website: \(appIgnored.groups)")
        let onlyDirect = UsageHistoryQuery(days: 7, dimension: "主机", text: "DIRECT", direction: "直连")
            .summarize([current, direct], now: queryNow, calendar: utc)
        precondition(onlyDirect.entries == [direct] && onlyDirect.groups.first?.0 == "direct.example")
        precondition(UsageJournal.csvCell("=1+1") == "\"'=1+1\"")
        precondition(UsageJournal.csvCell("a,\"b\"") == "\"a,\"\"b\"\"\"")
        precondition(UsageJournal.csvCell(" \t@SUM(A1)").hasPrefix("\"'"))
        precondition(UsageJournal.csv([row]).contains("slot,domain,host,node,direct,up,down\r\n"))
        precondition(!UsageJournal.csv([row]).contains("应用|a"))
        try UsageJournal.prune(in: directory)
        require(try UsageJournal.read(in: directory).isEmpty)
        try UsageJournal.persist(first, session: "core1", in: directory)
        try UsageJournal.persist(first, session: "core1", in: directory)
        var rows = try UsageJournal.read(in: directory)
        precondition(rows == [row], "Retry must not duplicate bytes")
        try UsageJournal.persist(ConcordUsageBatch(id: 11, entries: [row]), session: "core1", in: directory)
        try UsageJournal.persist(first, session: "core1", in: directory)
        rows = try UsageJournal.read(in: directory)
        precondition(rows.first?.up == 200 && rows.first?.down == 400)
        try UsageJournal.persist(first, session: "core2", in: directory)
        require(try UsageJournal.read(in: directory).first?.up == 300)

        var other = row
        other.app = "应用"
        other.domain = "a|example.com"
        precondition(other.identity != row.identity)
        other.host = "a\0b"
        let unicodeDirectory = home.appendingPathComponent("unicode")
        try UsageJournal.persist(ConcordUsageBatch(id: 1, entries: [other]), session: "unicode", in: unicodeDirectory)
        require(try UsageJournal.read(in: unicodeDirectory) == [other])
        precondition(UsageJournal.add(Int64.max, 1) == Int64.max)
        precondition(UsageJournal.add(-1, 3) == 3)
        let hugeDirectory = home.appendingPathComponent("overflow")
        var huge = row
        huge.up = Int64.max
        huge.down = -1
        try UsageJournal.persist(ConcordUsageBatch(id: 1, entries: [huge]), session: "huge", in: hugeDirectory)
        try UsageJournal.persist(ConcordUsageBatch(id: 2, entries: [row]), session: "huge", in: hugeDirectory)
        let hugeRows = try UsageJournal.read(in: hugeDirectory)
        precondition(hugeRows.first?.up == Int64.max)
        precondition(hugeRows.first?.down == row.down)

        let crossDirectory = home.appendingPathComponent("cross-day")
        var yesterday = row
        yesterday.slot -= 86_400_000
        try UsageJournal.persist(ConcordUsageBatch(id: 12, entries: [row]), session: "multi", in: crossDirectory)
        let across = ConcordUsageBatch(id: 12, entries: [row, yesterday])
        try UsageJournal.persist(across, session: "multi", in: crossDirectory)
        try UsageJournal.persist(across, session: "multi", in: crossDirectory)
        let crossRows = try UsageJournal.read(in: crossDirectory)
        precondition(crossRows.count == 2 && crossRows.allSatisfy { $0.up == 100 })
        precondition(UsageJournal.dateKey(0) == "1970-01-01")
        var expired = row
        expired.slot -= 100 * 86_400_000
        try UsageJournal.persist(ConcordUsageBatch(id: 13, entries: [expired]), session: "multi", in: crossDirectory)
        require(try UsageJournal.read(in: crossDirectory).count == 2)
        try UsageJournal.prune(in: crossDirectory)
        precondition(!FileManager.default.fileExists(atPath: crossDirectory.appendingPathComponent(UsageJournal.dateKey(expired.slot) + ".sqlite").path))

        let retryDirectory = home.appendingPathComponent("ack-retry")
        let recorder = CoreUsageRecorder(session: "retry")
        let source = BatchSource([first], failNextAck: true)
        do {
            try await recorder.collect(in: retryDirectory, take: { await source.take() }, ack: { try await source.ack($0) })
            preconditionFailure("Expected acknowledgment failure")
        } catch TestFailure.expected {}
        try await recorder.collect(in: retryDirectory, take: { await source.take() }, ack: { try await source.ack($0) })
        require(try UsageJournal.read(in: retryDirectory) == [row])
        let acked = await source.acknowledgments
        precondition(acked == [10])

        let corruptDirectory = home.appendingPathComponent("corrupt")
        try FileManager.default.createDirectory(at: corruptDirectory, withIntermediateDirectories: true)
        try Data("invalid JSON".utf8).write(to: corruptDirectory.appendingPathComponent(UsageJournal.dateKey(slot) + ".sqlite"))
        let badSource = BatchSource([first])
        do {
            try await CoreUsageRecorder().collect(in: corruptDirectory, take: { await badSource.take() }, ack: { try await badSource.ack($0) })
            preconditionFailure("Corrupt journal must refuse acknowledgment")
        } catch { }
        let badAcks = await badSource.acknowledgments
        precondition(badAcks.isEmpty)

        let entered = TestLatch()
        let release = TestLatch()
        let finalSource = BatchSource([first, ConcordUsageBatch(id: 11, entries: [row])])
        let finalRecorder = CoreUsageRecorder(session: "final")
        let finalDirectory = home.appendingPathComponent("final")
        let pending = Task {
            try await finalRecorder.collect(in: finalDirectory, take: {
                await entered.open()
                await release.wait()
                return await finalSource.take()
            }, ack: { try await finalSource.ack($0) })
        }
        await entered.wait()
        let final = Task {
            try await finalRecorder.collect(in: finalDirectory, afterPending: true,
                take: { await finalSource.take() }, ack: { try await finalSource.ack($0) })
        }
        await release.open()
        _ = try await pending.value
        _ = try await final.value
        require(try UsageJournal.read(in: finalDirectory).first?.up == 200)
        let calls = await finalSource.calls
        precondition(calls == 2, "Final drain must take a fresh batch after an in-flight collection")

        // Item 6: one unreadable/corrupt file must not hide the rest; hot journal recovers.
        let resilient = home.appendingPathComponent("resilient")
        try UsageJournal.persist(ConcordUsageBatch(id: 1, entries: [row]), session: "good", in: resilient)
        let badFile = resilient.appendingPathComponent("bad.sqlite")
        try Data("not a sqlite database".utf8).write(to: badFile)
        let report = try UsageJournal.readReport(in: resilient)
        require(report.entries == [row])
        require(report.issues.map(\.file) == ["bad.sqlite"])
        require(FileManager.default.fileExists(atPath: badFile.path))

        let hotDirectory = home.appendingPathComponent("hot")
        try FileManager.default.createDirectory(at: hotDirectory, withIntermediateDirectories: true)
        let hotFixture = try makeHotJournal(at: hotDirectory.appendingPathComponent("hot.sqlite"), slot: slot)
        precondition(hotFixture, "hot journal fixture must carry a non-empty journal")
        let hotReport = try UsageJournal.readReport(in: hotDirectory)
        precondition(hotReport.issues.isEmpty, "Hot journal must be rolled back and read: \(hotReport.issues)")
        require(hotReport.entries.count >= 1)

        // Item 7: per-file cache equals full read/summary; unchanged files are not re-read.
        let cacheDirectory = home.appendingPathComponent("cache")
        let utcNow = Date()
        let baseSlot = Int64(utcNow.timeIntervalSince1970 * 1000)
        var firstDay = row
        firstDay.slot = baseSlot - 2 * 86_400_000
        firstDay.domain = "two-days-ago.example"
        var secondDay = row
        secondDay.slot = baseSlot - 86_400_000
        secondDay.domain = "yesterday.example"
        secondDay.direct = true
        var todayRow = row
        todayRow.slot = baseSlot
        todayRow.domain = "today.example"
        try UsageJournal.persist(ConcordUsageBatch(id: 1, entries: [firstDay]), session: "c1", in: cacheDirectory)
        try UsageJournal.persist(ConcordUsageBatch(id: 2, entries: [secondDay]), session: "c1", in: cacheDirectory)
        try UsageJournal.persist(ConcordUsageBatch(id: 3, entries: [todayRow]), session: "c1", in: cacheDirectory)
        let cache = UsageJournalCache()
        let firstCached = try cache.readReport(in: cacheDirectory, now: utcNow)
        let full = try UsageJournal.read(in: cacheDirectory, now: utcNow)
        require(firstCached.entries == full && firstCached.issues.isEmpty)
        let query = UsageHistoryQuery(days: 7, dimension: "域名", text: "", direction: "全部")
        let cachedSummary = try cache.summarize(query, now: utcNow, calendar: utc, in: cacheDirectory)
        let fullSummary = query.summarize(full, now: utcNow, calendar: utc)
        require(cachedSummary.entries == fullSummary.entries && cachedSummary.up == fullSummary.up
            && cachedSummary.down == fullSummary.down && cachedSummary.proxy == fullSummary.proxy
            && cachedSummary.direct == fullSummary.direct)
        require(cachedSummary.series.count == fullSummary.series.count
            && zip(cachedSummary.series, fullSummary.series).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 })
        require(cachedSummary.groups.count == fullSummary.groups.count
            && zip(cachedSummary.groups, fullSummary.groups).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 })

        // Change only today's file; cached results must still match a full read/summary.
        var todayMore = todayRow
        todayMore.up += 50
        try UsageJournal.persist(ConcordUsageBatch(id: 4, entries: [todayMore]), session: "c1", in: cacheDirectory)
        let changedCached = try cache.readReport(in: cacheDirectory, now: utcNow)
        let changedFull = try UsageJournal.read(in: cacheDirectory, now: utcNow)
        require(changedCached.entries == changedFull && changedCached.entries.first(where: { $0.domain == "today.example" })?.up == todayRow.up + todayMore.up)
        let changedSummary = try cache.summarize(query, now: utcNow, calendar: utc, in: cacheDirectory)
        let changedFullSummary = query.summarize(changedFull, now: utcNow, calendar: utc)
        require(changedSummary.entries == changedFullSummary.entries && changedSummary.up == changedFullSummary.up
            && changedSummary.groups.map(\.0) == changedFullSummary.groups.map(\.0))

        // Unchanged past file is served from cache without reopening it.
        let pastFile = cacheDirectory.appendingPathComponent(UsageJournal.dateKey(firstDay.slot) + ".sqlite")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: pastFile.path)
        let cachedHit = try cache.readReport(in: cacheDirectory, now: utcNow)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: pastFile.path)
        require(cachedHit.issues.isEmpty && cachedHit.entries == changedFull)

        // Item 8: a fresh core-start session accepts a batch id lower than the previous session's ack.
        let sessionDirectory = home.appendingPathComponent("sessions")
        try UsageJournal.persist(ConcordUsageBatch(id: 100, entries: [row]), session: "core-start-1", in: sessionDirectory)
        try UsageJournal.persist(ConcordUsageBatch(id: 1, entries: [row]), session: "core-start-2", in: sessionDirectory)
        require(try UsageJournal.read(in: sessionDirectory).first?.up == 200)

        print("PASS: usage settings, filtering, totals, CSV escaping, retries, sessions, cross-day recovery, overflow, retention, corrupt data refusal and final drain")
    }
}
