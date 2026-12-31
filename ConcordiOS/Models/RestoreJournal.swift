import CryptoKit
import Foundation

/// Makes a restore all or nothing, also when the app is killed in the middle.
///
/// 1. `begin` copies everything a restore may change into the App Group,
///    flushes it to disk and only then writes the marker.
/// 2. The restore changes the real data.
/// 3. `commit` flushes the new data and removes the marker. That one unlink
///    is the moment the restore counts.
///
/// While the marker exists the copy is the truth: `recover` puts it back at
/// the next launch, before any store reads. It only replaces what differs and
/// removes the marker last, so being killed again just means starting over.
/// Rolling back needs nothing but the copy; finishing the restore instead
/// would need the whole backup and every store.
///
/// The app holds a file lock while it works. The system drops it when the
/// process dies, which is how the extension tells "running" from "killed".
final class RestoreJournal {
    enum Recovery: Equatable {
        case clean
        case rolledBack
        /// Another process is restoring or rolling back right now.
        case busy
        /// Could not be put back yet; the marker and the copy are still there.
        case failed(String)
        /// The copy itself is unreadable.
        case damaged
    }

    enum Failure: LocalizedError {
        case unfinished
        case noSpace(needed: Int64)
        case preferences
        case system(String, Int32)

        var errorDescription: String? {
            switch self {
            case .unfinished:
                return "backup.error.unfinished".l10n(zh: "上一次恢复还没有收尾，请关闭并重新打开 App 后再试")
            case .noSpace(let needed):
                return "backup.error.noSpace".l10n(
                    zh: "存储空间不够：恢复前要先保存一份现有数据，至少需要 %@ 可用空间。未做任何改动",
                    ByteCountFormatter.string(fromByteCount: needed, countStyle: .file))
            case .preferences:
                return "backup.error.preferences".l10n(zh: "系统没有保存设置")
            case .system(let name, let code):
                return "\(name): \(String(cString: strerror(code)))"
            }
        }
    }

    /// Files and folders in the App Group that hold the user's data.
    static let items: Set<String> = [
        "profiles", "mitm", "mitm-modules", "providers", "clash-providers", "custom-rule-providers",
        "config.yaml", "added-rules.json", "added-rules-disabled.json", "custom-proxies.json",
        "custom-proxies-raw.json", "filter-overrides.json", "extend-config.json", "overrides.json",
        "named-filters.json", "custom-profiles.json", "custom-subscriptions.json", "clash-providers.json",
        "exit-targets.json", "selections.json", "inbound-access.json", "mesh.json", "dns.json",
        "dns-source.json", "general.json", "general-overlay.json", "tunnel.json", "mitm.json",
        "module-mitm.json", "sniffer.json", "ntp.json", "hosts.json", "traffic.json", "ssid-direct.json",
        "routing-switches.json", "usage-settings.json",
    ]

    static let folderName = "restore-journal"
    static let lockName = "restore-journal.lock"
    /// Never named by a backup: a file in it could end or fake a restore.
    static let reservedNames: Set<String> = [folderName, lockName]
    /// Kept free on top of the copy and the new data.
    static let reserve: Int64 = 20 << 20

    /// Replaced by the tests.
    static var freeBytes: (URL) -> Int64? = { url in
        let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return [values?.volumeAvailableCapacity.map(Int64.init), values?.volumeAvailableCapacityForImportantUsage]
            .compactMap { $0 }.max()
    }

    private struct Manifest: Codable {
        struct Entry: Codable {
            var path: String
            /// Nil for a folder.
            var sha256: String?
        }
        var items: [String]
        var entries: [Entry]
        var preferences: String
    }

    private let container: URL
    private let items: [String]
    private var lock: Int32

    private init(container: URL, items: [String], lock: Int32) {
        self.container = container
        self.items = items
        self.lock = lock
    }

    deinit { unlock() }

    private func unlock() {
        if lock >= 0 { close(lock) }
        lock = -1
    }

    // MARK: Restore

    /// Throws before anything was changed.
    static func begin(container: URL, items: Set<String>, newBytes: Int64) throws -> RestoreJournal {
        let files = FileManager.default
        guard let lock = takeLock(container, wait: 0) else { throw Failure.unfinished }
        let journal = RestoreJournal(container: container, items: items.sorted(), lock: lock)
        guard !files.fileExists(atPath: marker(container).path) else { throw Failure.unfinished }
        let folder = folder(container)
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }

        let current = paths(in: container, items: journal.items)
        let oldBytes = current.reduce(Int64(0)) { $0 + size(container.appendingPathComponent($1)) }
        let needed = oldBytes + newBytes + reserve
        if let free = freeBytes(container), free < needed { throw Failure.noSpace(needed: needed) }

        do {
            // The same protection as the data itself: a VPN start on a locked
            // phone has to be able to read the copy.
            try files.createDirectory(at: copies(container), withIntermediateDirectories: true,
                                      attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var excluded = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
            for item in journal.items where exists(container.appendingPathComponent(item)) {
                try files.copyItem(at: container.appendingPathComponent(item), to: copies(container).appendingPathComponent(item))
            }
            var entries: [Manifest.Entry] = []
            for path in paths(in: copies(container), items: journal.items) {
                let url = copies(container).appendingPathComponent(path)
                try flush(url)
                entries.append(.init(path: path, sha256: isFolder(url) ? nil : try digest(url)))
            }
            let preferences = try PropertyListSerialization.data(
                fromPropertyList: savedPreferences(), format: .binary, options: 0)
            try write(preferences, to: folder.appendingPathComponent("preferences.plist"))
            let manifest = try JSONEncoder().encode(
                Manifest(items: journal.items, entries: entries, preferences: digest(preferences)))
            try write(manifest, to: folder.appendingPathComponent("manifest.json"))
            try flush(copies(container))
            try flush(folder, toDisk: true)
            let draft = folder.appendingPathComponent("active.new")
            try write(Data(digest(manifest).utf8), to: draft)
            try move(draft, to: marker(container))
            try flush(folder, toDisk: true)
        } catch {
            // Nothing was changed yet. Without the marker the copy means nothing.
            unlink(marker(container).path)
            try? files.removeItem(at: folder)
            throw error
        }
        return journal
    }

    /// From here on the new data counts. Throws while the old data still does.
    func commit() throws {
        // Many stores save with `try?`: a disk that filled up meanwhile must
        // not pass as a finished restore.
        if let free = Self.freeBytes(container), free < Self.reserve / 4 { throw Failure.noSpace(needed: Self.reserve) }
        for path in Self.paths(in: container, items: items) { try Self.flush(container.appendingPathComponent(path)) }
        try Self.flush(container, toDisk: true)
        guard UserDefaults.standard.synchronize() else { throw Failure.preferences }
        try Self.finish(container)
        unlock()
    }

    /// Puts everything back while the app keeps running. False when that did
    /// not work; the next launch then tries again.
    func rollBack() -> Bool {
        defer { unlock() }
        return Self.putBack(container, preferences: true) == .rolledBack
    }

    // MARK: Launch

    /// Call before anything reads the user's data. The extension cannot reach
    /// the app's preferences: it puts the files back, which is all it reads,
    /// and leaves the marker so that the app does the whole job again.
    static func recover(container: URL, preferences: Bool, wait: TimeInterval) -> Recovery {
        let files = FileManager.default
        if preferences { removeUnfinishedWrites(container) }
        guard files.fileExists(atPath: marker(container).path) else {
            // Leftovers of a restore that was killed before or after it counted.
            // Only the app may tidy up: for the extension this may be a restore
            // that is just starting.
            if preferences, files.fileExists(atPath: folder(container).path), let lock = takeLock(container, wait: 0) {
                if !files.fileExists(atPath: marker(container).path) { try? files.removeItem(at: folder(container)) }
                close(lock)
            }
            return .clean
        }
        guard let lock = takeLock(container, wait: wait) else { return .busy }
        defer { close(lock) }
        guard files.fileExists(atPath: marker(container).path) else { return .clean }
        return putBack(container, preferences: preferences)
    }

    /// An atomic write that is killed leaves its temporary file next to the
    /// target, with the same content. Only names that Foundation gives, and
    /// only old ones: the extension may be writing right now.
    private static func removeUnfinishedWrites(_ container: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: container.path)) ?? [] {
            let base = name.replacingOccurrences(
                of: "\\.sb-[0-9a-f]{8}-[A-Za-z0-9]{6}$", with: "", options: .regularExpression)
            guard base != name && items.contains(base)
                    || name.range(of: "^\\.dat\\.nosync[0-9a-f]+\\.[A-Za-z0-9]{6}$", options: .regularExpression) != nil
            else { continue }
            let url = container.appendingPathComponent(name)
            guard let info = info(url), info.st_mode & S_IFMT == S_IFREG,
                  Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 60 else { continue }
            unlink(url.path)
        }
    }

    /// The user's own decision when the copy is damaged: keep what is there.
    static func giveUp(container: URL) {
        try? finish(container)
    }

    private static func putBack(_ container: URL, preferences: Bool) -> Recovery {
        let files = FileManager.default
        let folder = folder(container)
        let manifest: Manifest
        var saved: [String: Any] = [:]
        do {
            let seal = try Data(contentsOf: marker(container))
            let bytes = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
            guard Data(digest(bytes).utf8) == seal,
                  let decoded = try? JSONDecoder().decode(Manifest.self, from: bytes) else { return .damaged }
            manifest = decoded
            for entry in manifest.entries {
                guard let sha256 = entry.sha256 else { continue }
                let copy = copies(container).appendingPathComponent(entry.path)
                guard exists(copy) else { return .damaged }
                guard try digest(copy) == sha256 else { return .damaged }
            }
            if preferences {
                let bytes = try Data(contentsOf: folder.appendingPathComponent("preferences.plist"))
                guard digest(bytes) == manifest.preferences,
                      let list = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
                else { return .damaged }
                saved = list
            }
        } catch {
            // Unreadable for now, for example before the first unlock.
            return .failed(error.localizedDescription)
        }
        do {
            let old = Dictionary(manifest.entries.map { ($0.path, $0) }) { $1 }
            // Deepest first, so a new folder is empty when its turn comes.
            for path in paths(in: container, items: manifest.items).reversed() {
                let url = container.appendingPathComponent(path)
                if let entry = old[path], (entry.sha256 == nil) == isFolder(url) { continue }
                try files.removeItem(at: url)
            }
            for entry in manifest.entries {
                let target = container.appendingPathComponent(entry.path)
                guard let sha256 = entry.sha256 else {
                    if !exists(target) { try files.createDirectory(at: target, withIntermediateDirectories: true) }
                    continue
                }
                if exists(target), try digest(target) == sha256 { continue }
                // A clone on APFS: works on a full disk and costs no memory.
                let draft = folder.appendingPathComponent("draft")
                if exists(draft) { try files.removeItem(at: draft) }
                try files.copyItem(at: copies(container).appendingPathComponent(entry.path), to: draft)
                try flush(draft)
                try move(draft, to: target)
            }
            for path in paths(in: container, items: manifest.items) where isFolder(container.appendingPathComponent(path)) {
                try flush(container.appendingPathComponent(path))
            }
            try flush(container, toDisk: true)
            guard preferences else { return .rolledBack }
            let now = savedPreferences()
            for key in now.keys where saved[key] == nil { UserDefaults.standard.removeObject(forKey: key) }
            for (key, value) in saved where !(value as AnyObject).isEqual(now[key]) {
                UserDefaults.standard.set(value, forKey: key)
            }
            guard UserDefaults.standard.synchronize() else { throw Failure.preferences }
            try finish(container)
            return .rolledBack
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: Pieces

    private static func folder(_ container: URL) -> URL { container.appendingPathComponent(folderName) }
    private static func copies(_ container: URL) -> URL { folder(container).appendingPathComponent("old") }
    private static func marker(_ container: URL) -> URL { folder(container).appendingPathComponent("active") }

    private static func savedPreferences() -> [String: Any] {
        UserDefaults.standard.dictionaryRepresentation()
            .filter { $0.key.hasPrefix("ConcordiOS.") || $0.key.hasPrefix("concord.") }
    }

    /// The marker goes first: a copy without it is only a leftover.
    private static func finish(_ container: URL) throws {
        guard unlink(marker(container).path) == 0 else { throw Failure.system("unlink", errno) }
        try? flush(folder(container), toDisk: true)
        try? FileManager.default.removeItem(at: folder(container))
    }

    private static func takeLock(_ container: URL, wait: TimeInterval) -> Int32? {
        let descriptor = open(container.appendingPathComponent(lockName).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        let end = Date().addingTimeInterval(wait)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < end else { close(descriptor); return nil }
            usleep(100_000)
        }
        return descriptor
    }

    /// The items and everything below them, parents first.
    private static func paths(in base: URL, items: [String]) -> [String] {
        items.sorted().flatMap { item -> [String] in
            let url = base.appendingPathComponent(item)
            guard exists(url) else { return [] }
            guard isFolder(url) else { return [item] }
            return [item] + (FileManager.default.subpaths(atPath: url.path) ?? []).sorted().map { "\(item)/\($0)" }
        }
    }

    private static func info(_ url: URL) -> stat? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info : nil
    }
    private static func exists(_ url: URL) -> Bool { info(url) != nil }
    private static func isFolder(_ url: URL) -> Bool { info(url).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false }
    private static func size(_ url: URL) -> Int64 { info(url).map { $0.st_mode & S_IFMT == S_IFREG ? $0.st_size : 0 } ?? 0 }

    private static func digest(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    /// In small pieces: the extension has about 50 MB for everything.
    private static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            guard let piece = try file.read(upToCount: 1 << 16), !piece.isEmpty else { return false }
            hash.update(data: piece)
            return true
        }) {}
        return hex(hash.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url)
        try flush(url)
    }

    private static func move(_ source: URL, to target: URL) throws {
        guard rename(source.path, target.path) == 0 else { throw Failure.system("rename", errno) }
    }

    /// `toDisk` also empties the drive's own cache, once per step.
    private static func flush(_ url: URL, toDisk: Bool = false) throws {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.system("open", errno) }
        defer { close(descriptor) }
        if toDisk, fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        guard fsync(descriptor) == 0 else { throw Failure.system("fsync", errno) }
    }
}
