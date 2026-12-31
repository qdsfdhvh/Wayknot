import Foundation
import Combine
import Compression

// MARK: - Backup / restore (FlClash: backup & restore)
// FlClash can export all of its data and import it back. There is no
// Concord API for this — it is pure client work: the backup is ONE
// zip file holding every app-owned file in the App Group container
// (profiles, config.yaml, settings JSONs, MITM modules + resources)
// plus a userdefaults.json capturing the UserDefaults blobs the
// stores keep there (profiles metadata, settings, theme, core mode,
// and every other persisted user setting — see
// backupUserDefaultsKeys).
// Live snapshots (snapshots/*.json) are NOT backed up: the extension
// rewrites them continuously and they regenerate on the next refresh.
//
// The zip is written and read by ZipArchive below — a stored-only
// (method 0) writer, and a reader that also accepts deflate
// (method 8, the default of Files and most zip tools), so a backup
// re-saved by another tool still restores. No third-party dependency.
//
// Restore is all-or-nothing: the zip is unpacked in memory and
// validated (manifest + CRCs) BEFORE anything is touched; the
// current data is copied first, and any failure during the replace
// puts the copy back, at the next launch if the app was killed (see
// RestoreJournal). A corrupt file therefore reports a clear error
// and leaves the app untouched.

/// Minimal ZIP (method 0 stored + method 8 deflate) writer/reader.
/// The writer stores uncompressed; the reader also inflates deflate
/// entries (Compression framework, see inflateRawDeflate), so backups re-saved by Files or another
/// tool restore. No encryption, no multi-disk.
enum ZipArchive {
    struct Entry {
        let path: String
        let data: Data
    }

    enum ZipError: LocalizedError {
        case invalidArchive(String)
        case unsupportedMethod(Int)
        case corruptEntry(String)
        case tooLarge
        case encrypted

        var errorDescription: String? {
            switch self {
            case .invalidArchive(let detail): return "不是有效的备份文件（\(detail)）"
            case .unsupportedMethod(let method): return "备份文件用了不支持的压缩方式（方法 \(method)，只支持未压缩存储和 deflate）"
            case .corruptEntry(let detail): return "备份文件损坏：\(detail)"
            case .tooLarge: return "备份文件太大：最大支持 \(ZipArchive.maxFileSize >> 20) MB，解压后最大 \(ZipArchive.maxContentSize >> 20) MB"
            case .encrypted: return "备份文件加了密码，请先解压并重新压缩成不带密码的 ZIP"
            }
        }
    }

    /// Everything is unpacked in memory, so a file that would not fit
    /// is refused before it is read. Real backups are a few MB.
    static let maxFileSize = 200 << 20
    static let maxContentSize = 300 << 20

    static func readFile(_ url: URL) throws -> Data {
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > maxFileSize {
            throw ZipError.tooLarge
        }
        return try Data(contentsOf: url)
    }

    /// Inflates one raw-deflate (RFC 1951) stream — the compression
    /// ZIP method 8 uses, and what COMPRESSION_ZLIB means in the
    /// Compression framework (no zlib header). Stops as soon as the
    /// output outgrows expectedSize; the caller checks the length and
    /// the CRC-32.
    private static func inflateRawDeflate(_ data: Data, expectedSize: Int) -> Data? {
        guard !data.isEmpty, expectedSize >= 0 else { return Data() }
        // compression_stream has no zero-arg init in Swift, and its
        // memberwise init takes NON-optional pointers, so a nil
        // literal does not compile either. A 1-byte dummy buffer
        // stands in for the pointers until the real ones are
        // assigned below; compression_stream_init never
        // dereferences them. (destroy's defer is registered after
        // dummy's, so it runs first.)
        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }
        var stream = compression_stream(dst_ptr: dummy, dst_size: 0, src_ptr: UnsafePointer(dummy), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }
        let input = data
        var output = Data()
        output.reserveCapacity(expectedSize)
        let chunkSize = 65_536
        var outBuffer = [UInt8](repeating: 0, count: chunkSize)
        return input.withUnsafeBytes { inputPtr -> Data? in
            guard let inputBase = inputPtr.baseAddress else { return nil }
            stream.src_ptr = inputBase.assumingMemoryBound(to: UInt8.self)
            stream.src_size = input.count
            while true {
                let produced: Int = outBuffer.withUnsafeMutableBytes { outPtr -> Int in
                    guard let outBase = outPtr.baseAddress else { return 0 }
                    stream.dst_ptr = outBase.assumingMemoryBound(to: UInt8.self)
                    stream.dst_size = chunkSize
                    let status = compression_stream_process(&stream, 0)
                    let count = chunkSize - stream.dst_size
                    if count > 0 {
                        output.append(outBase.assumingMemoryBound(to: UInt8.self), count: count)
                    }
                    if status == COMPRESSION_STATUS_END { return -1 }
                    if status == COMPRESSION_STATUS_ERROR { return -2 }
                    return count
                }
                if produced == -1 { break }
                // No end marker: stop on a stream error, or when the
                // input is exhausted and this pass produced nothing.
                if output.count > expectedSize || produced == -2 || (produced == 0 && stream.src_size == 0) { break }
            }
            return output
        }
    }

    // MARK: CRC-32 (IEEE 802.3)

    private static let crcTable: [UInt32] = {
        (0..<256).map { index in
            var crc = UInt32(index)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (0xEDB88320 ^ (crc >> 1)) : (crc >> 1)
            }
            return crc
        }
    }()

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    // MARK: DOS date/time

    private static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, parts.year ?? 1980)
        let hourBits = (parts.hour ?? 0) << 11
        let minuteBits = (parts.minute ?? 0) << 5
        let secondBits = (parts.second ?? 0) / 2
        let time = UInt16(hourBits | minuteBits | secondBits)
        let yearBits = (year - 1980) << 9
        let monthBits = (parts.month ?? 1) << 5
        let dayBits = parts.day ?? 1
        let dosDate = UInt16(yearBits | monthBits | dayBits)
        return (time, dosDate)
    }

    // MARK: Little-endian appends

    private static func append16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func append32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func read16(_ data: Data, _ offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func read32(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        return UInt32(data[offset]) | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16) | (UInt32(data[offset + 3]) << 24)
    }

    // MARK: Create

    static func create(entries: [Entry], date: Date = Date()) throws -> Data {
        var out = Data()
        var central = Data()
        let (dosTime, dosDate) = dosDateTime(date)
        for entry in entries {
            guard let nameData = entry.path.data(using: .utf8) else { continue }
            let crc = crc32(entry.data)
            let offset = UInt32(out.count)
            // Local file header.
            append32(&out, 0x04034B50)
            append16(&out, 20) // version needed
            append16(&out, 0) // flags
            append16(&out, 0) // method: stored
            append16(&out, dosTime)
            append16(&out, dosDate)
            append32(&out, crc)
            append32(&out, UInt32(entry.data.count))
            append32(&out, UInt32(entry.data.count))
            append16(&out, UInt16(nameData.count))
            append16(&out, 0) // extra length
            out.append(nameData)
            out.append(entry.data)
            // Central directory record.
            append32(&central, 0x02014B50)
            append16(&central, 20) // version made by
            append16(&central, 20) // version needed
            append16(&central, 0)
            append16(&central, 0)
            append16(&central, dosTime)
            append16(&central, dosDate)
            append32(&central, crc)
            append32(&central, UInt32(entry.data.count))
            append32(&central, UInt32(entry.data.count))
            append16(&central, UInt16(nameData.count))
            append16(&central, 0)
            append16(&central, 0)
            append16(&central, 0)
            append16(&central, 0)
            append32(&central, 0) // external attributes
            append32(&central, offset)
            central.append(nameData)
        }
        let centralOffset = UInt32(out.count)
        out.append(central)
        // End of central directory.
        append32(&out, 0x06054B50)
        append16(&out, 0)
        append16(&out, 0)
        append16(&out, UInt16(entries.count))
        append16(&out, UInt16(entries.count))
        append32(&out, UInt32(central.count))
        append32(&out, centralOffset)
        append16(&out, 0)
        return out
    }

    // MARK: Extract

    static func extract(_ data: Data) throws -> [Entry] {
        // Find the end-of-central-directory record (last 64 KiB + 22).
        let scanStart = max(0, data.count - 65_557)
        var eocd = -1
        var cursor = data.count - 22
        while cursor >= scanStart {
            if read32(data, cursor) == 0x06054B50 {
                eocd = cursor
                break
            }
            cursor -= 1
        }
        guard eocd >= 0 else {
            throw ZipError.invalidArchive("找不到 ZIP 结束标记")
        }
        let count = Int(read16(data, eocd + 10))
        let centralOffset = Int(read32(data, eocd + 16))
        guard count > 0, centralOffset >= 0, centralOffset < data.count else {
            throw ZipError.invalidArchive("中央目录为空或越界")
        }
        var entries: [Entry] = []
        var contentSize = 0
        var offset = centralOffset
        for _ in 0..<count {
            guard offset + 46 <= data.count, read32(data, offset) == 0x02014B50 else {
                throw ZipError.invalidArchive("中央目录损坏")
            }
            guard read16(data, offset + 8) & 1 == 0 else { throw ZipError.encrypted }
            let method = read16(data, offset + 10)
            let crc = read32(data, offset + 16)
            let compressedSize = Int(read32(data, offset + 20))
            let uncompressedSize = Int(read32(data, offset + 24))
            contentSize += uncompressedSize
            guard contentSize <= maxContentSize else { throw ZipError.tooLarge }
            let nameLength = Int(read16(data, offset + 28))
            let extraLength = Int(read16(data, offset + 30))
            let commentLength = Int(read16(data, offset + 32))
            let localOffset = Int(read32(data, offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLength <= data.count else {
                throw ZipError.invalidArchive("文件名越界")
            }
            guard let path = String(data: data[nameStart..<(nameStart + nameLength)], encoding: .utf8) else {
                throw ZipError.invalidArchive("文件名不是 UTF-8")
            }
            // Reject directory traversal and absolute paths: a backup
            // must never write outside the App Group container.
            let normalized = path.replacingOccurrences(of: "\\", with: "/")
            if normalized.hasPrefix("/") || normalized.split(separator: "/").contains("..") {
                throw ZipError.corruptEntry("非法路径 \(path)")
            }
            guard method == 0 || method == 8 else { throw ZipError.unsupportedMethod(Int(method)) }
            // Local header: 30 bytes + name + extra, then the data.
            guard localOffset + 30 <= data.count, read32(data, localOffset) == 0x04034B50 else {
                throw ZipError.invalidArchive("本地文件头损坏")
            }
            let localNameLength = Int(read16(data, localOffset + 26))
            let localExtraLength = Int(read16(data, localOffset + 28))
            let dataStart = localOffset + 30 + localNameLength + localExtraLength
            guard dataStart + compressedSize <= data.count else {
                throw ZipError.corruptEntry("文件 \(path) 长度不对")
            }
            let fileData: Data
            if method == 0 {
                guard compressedSize == uncompressedSize else {
                    throw ZipError.corruptEntry("文件 \(path) 长度不对")
                }
                fileData = Data(data[dataStart..<(dataStart + compressedSize)])
            } else {
                // Deflate: inflate, then check the real length and
                // CRC-32 below (the same checks as stored entries).
                guard let inflated = inflateRawDeflate(Data(data[dataStart..<(dataStart + compressedSize)]), expectedSize: uncompressedSize),
                      inflated.count == uncompressedSize else {
                    throw ZipError.corruptEntry("文件 \(path) 解压失败或长度不对")
                }
                fileData = inflated
            }
            guard crc32(fileData) == crc else {
                throw ZipError.corruptEntry("文件 \(path) 校验失败")
            }
            entries.append(Entry(path: path, data: fileData))
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return entries
    }
}

// MARK: - Backup store

final class BackupStore: ObservableObject {
    static let manifestFileName = "manifest.json"
    static let userDefaultsFileName = "userdefaults.json"

    /// UserDefaults keys that hold app state (everything else in the
    /// backup is files in the App Group container). Everything the
    /// UI claims the backup contains lives here — not just the four
    /// original blobs (audit B7): WebDAV account, icon set, font,
    /// language, disclaimer consent, geo settings, MITM H2 /
    /// decrypt-untrusted, dashboard layout / display keys, update
    /// timestamps, port keys, proxy-list display keys, and the
    /// per-store blobs (sniffer / NTP / overrides / on-demand).
    static let backupUserDefaultsKeys = [
        // Original four blobs.
        "ConcordiOS.profiles.v1",
        "ConcordiOS.settings.v1",
        "ConcordiOS.theme.v1",
        "ConcordiOS.mode.v1",
        // Per-store blobs.
        "ConcordiOS.sniffer.v1",
        "ConcordiOS.ntp.v1",
        "ConcordiOS.overrides.v1",
        "ConcordiOS.ondemand.v1",
        // WebDAV account.
        "ConcordiOS.webdav.url",
        "ConcordiOS.webdav.username",
        "ConcordiOS.webdav.password",
        "ConcordiOS.webdav.fileName",
        // Icon set / font / language / disclaimer.
        "ConcordiOS.iconSet.pack.v1",
        "ConcordiOS.font.family.v1",
        "ConcordiOS.appLanguage",
        "ConcordiOS.disclaimer.consented",
        "ConcordiOS.disclaimer.consentedAt",
        // Geo settings.
        "ConcordiOS.geoAutoUpdate",
        "ConcordiOS.geoAutoUpdateHours",
        "ConcordiOS.geoLastUpdate",
        "ConcordiOS.geoURL.MMDB",
        "ConcordiOS.geoURL.GEOSITE",
        "ConcordiOS.geoURL.ASN",
        // MITM flags stored outside settings.v1.
        "ConcordiOS.mitmH2",
        "ConcordiOS.mitmDecryptUntrusted",
        "ConcordiOS.mitmCaTrustReady",
        // Dashboard layout / display.
        "ConcordiOS.dashboard.order",
        "ConcordiOS.dashboard.show.vpn",
        "ConcordiOS.dashboard.show.status",
        "ConcordiOS.dashboard.show.speed",
        "ConcordiOS.dashboard.show.stats",
        "ConcordiOS.dashboard.show.profile",
        "ConcordiOS.dashboard.show.mode",
        "ConcordiOS.dashboard.show.groups",
        "ConcordiOS.dashboard.show.memory",
        "ConcordiOS.dashboard.show.services",
        "ConcordiOS.dashboard.show.intranet",
        // Ports / misc.
        "ConcordiOS.httpPort",
        "ConcordiOS.redirPort",
        "ConcordiOS.tproxyPort",
        "ConcordiOS.dnsListenRoutingMark",
        "ConcordiOS.findProcessModeAlways",
        // Proxy-list display.
        "ConcordiOS.proxies.style",
        "ConcordiOS.proxies.sort",
        "ConcordiOS.proxies.layout",
        "ConcordiOS.proxies.cardType",
        "ConcordiOS.proxies.iconStyle",
        "ConcordiOS.proxies.hideTimeout",
        // User-imported group icon pack (Settings → 图标源, v0.2.53).
        "ConcordiOS.iconPack.v1",
        // User-imported icon sets (Settings → 图标集, v0.2.54).
        "ConcordiOS.iconSet.imported.v1",
        // Restore strategy chosen on the backup page (v0.2.54).
        "ConcordiOS.backup.restoreStrategy",
    ]

    /// Keys whose UserDefaults value is a String (the rest are Data
    /// or plist scalars — see UserDefaultsBackup.plistValues).
    private static let stringKeys: Set<String> = [
        "ConcordiOS.mode.v1",
        "ConcordiOS.webdav.url",
        "ConcordiOS.webdav.username",
        "ConcordiOS.webdav.password",
        "ConcordiOS.webdav.fileName",
        "ConcordiOS.iconSet.pack.v1",
        "ConcordiOS.font.family.v1",
        "ConcordiOS.appLanguage",
        "ConcordiOS.geoURL.MMDB",
        "ConcordiOS.geoURL.GEOSITE",
        "ConcordiOS.geoURL.ASN",
        "ConcordiOS.dashboard.order",
        "ConcordiOS.proxies.style",
        "ConcordiOS.proxies.sort",
        "ConcordiOS.proxies.layout",
        "ConcordiOS.proxies.cardType",
        "ConcordiOS.proxies.iconStyle",
        "ConcordiOS.backup.restoreStrategy",
    ]

    /// Keys whose value is a Data blob (Codable store snapshots).
    private static let dataKeys: Set<String> = [
        "ConcordiOS.profiles.v1",
        "ConcordiOS.settings.v1",
        "ConcordiOS.theme.v1",
        "ConcordiOS.sniffer.v1",
        "ConcordiOS.ntp.v1",
        "ConcordiOS.overrides.v1",
        "ConcordiOS.ondemand.v1",
        "ConcordiOS.iconSet.imported.v1",
    ]

    @Published var statusMessage: String?
    @Published var lastError: String?
    @Published var isWorking = false

    /// How a restore treats data the backup does not contain
    /// (FlClash: 备份与恢复 -> 恢复选项；lib/database/database.dart
    /// setAllWithBatch = replace, putAll = merge).
    enum RestoreStrategy: String, CaseIterable, Identifiable {
        /// Merge: files and settings not in the backup are kept.
        case compatible
        /// Replace: the backup replaces everything in scope.
        case override

        var id: String { rawValue }

        private var key: String {
            switch self {
            case .compatible: return "backup.strategy.merge"
            case .override: return "backup.strategy.replace"
            }
        }
        var label: String { key.l10n }
        /// What happens to the data already here.
        var detail: String { (key + ".detail").l10n }
    }

    static let restoreStrategyKey = "ConcordiOS.backup.restoreStrategy"

    /// The restore strategy chosen on the backup page; persisted so
    /// the choice (and the backup itself) survives reinstalls.
    @Published var restoreStrategy: RestoreStrategy {
        didSet { UserDefaults.standard.set(restoreStrategy.rawValue, forKey: Self.restoreStrategyKey) }
    }

    init() {
        let raw = UserDefaults.standard.string(forKey: Self.restoreStrategyKey)
        self.restoreStrategy = RestoreStrategy(rawValue: raw ?? "") ?? .compatible
    }

    struct Manifest: Codable {
        let format: String
        let version: Int
        let appVersion: String
        let createdAt: TimeInterval
        let files: [String]
    }

    struct UserDefaultsBackup: Codable {
        /// key -> base64 of the raw value (Data as-is, String as UTF-8).
        let values: [String: String]
        let stringKeys: [String]
        /// key -> base64 of a binary-plist encoding of the value,
        /// for plist scalars (Bool / Int / Double) that are neither
        /// Data nor String. Absent in backups written before v0.2.36.
        let plistValues: [String: String]

        init(values: [String: String], stringKeys: [String], plistValues: [String: String] = [:]) {
            self.values = values
            self.stringKeys = stringKeys
            self.plistValues = plistValues
        }

        private enum CodingKeys: String, CodingKey {
            case values, stringKeys, plistValues
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            values = try c.decodeIfPresent([String: String].self, forKey: .values) ?? [:]
            stringKeys = try c.decodeIfPresent([String].self, forKey: .stringKeys) ?? []
            plistValues = try c.decodeIfPresent([String: String].self, forKey: .plistValues) ?? [:]
        }

        func has(_ key: String) -> Bool { values[key] != nil || plistValues[key] != nil }
    }

    // MARK: - FlClash-format backup (see FlClashBackup.swift)

    /// Build a FlClash-format backup zip (config.json +
    /// database.sqlite + the file entries) in tmp and return its
    /// URL for ShareLink. The file name is upstream's
    /// FlClash_backup_YYYY-MM-DD.zip.
    /// It holds private keys: hand it to BackupFiles.remove when done.
    func createFlClashBackup(context: FlClashExportContext) async throws -> URL {
        let entries = try FlClashExport.buildEntries(context: context)
        // Never hand out a backup this app would refuse to restore.
        for entry in entries where entry.path.hasSuffix(".json") {
            try BackupJSON.check(entry.data, name: entry.path, maxBytes:
                entry.path == BackupExtras.entryName ? BackupJSON.maxFileListBytes : BackupJSON.maxBytes)
        }
        return try BackupFiles.write(try ZipArchive.create(entries: entries), name: FlClashExport.fileName())
    }

    /// A backup that was read and checked. Nothing has been changed yet.
    struct Loaded {
        fileprivate enum Content {
            case flClash(FlClashBackupData)
            case own(manifest: Manifest, files: [String: Data], defaults: UserDefaultsBackup)
        }
        fileprivate let content: Content
        /// Unpacked size, for the free space check.
        fileprivate let bytes: Int64

        /// False for a backup with settings only.
        var hasData: Bool {
            switch content {
            case .flClash(let data): return data.hasDatabase
            case .own(_, _, let defaults): return defaults.has("ConcordiOS.profiles.v1")
            }
        }
    }

    /// Reads a backup picked with fileImporter. Auto-detects the format: a
    /// zip containing config.json is FlClash's (upstream errors verbatim),
    /// anything else has to be the old concord-ios one. No format-picker UI.
    static func load(_ pickedURL: URL) throws -> Loaded {
        let accessing = pickedURL.startAccessingSecurityScopedResource()
        defer { if accessing { pickedURL.stopAccessingSecurityScopedResource() } }
        let zipData: Data
        do {
            zipData = try ZipArchive.readFile(pickedURL)
        } catch let error as ZipArchive.ZipError {
            throw error
        } catch {
            throw NSError(domain: "ConcordiOS", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "读取备份文件失败：\(error.localizedDescription)"])
        }
        let entries = try ZipArchive.extract(zipData)
        let bytes = entries.reduce(Int64(0)) { $0 + Int64($1.data.count) }
        if entries.contains(where: { $0.path == "config.json" }) {
            return Loaded(content: .flClash(try FlClashArchiveReader.read(entries: entries)), bytes: bytes)
        }
        return Loaded(content: try readOwn(entries), bytes: bytes)
    }

    /// The old concord-ios format: the files as they were, and the preferences.
    private static func readOwn(_ entries: [ZipArchive.Entry]) throws -> Loaded.Content {
        var byPath: [String: Data] = [:]
        for entry in entries { byPath[entry.path] = entry.data }
        try BackupJSON.check(byPath[manifestFileName], name: manifestFileName, maxBytes: BackupJSON.maxBytes)
        try BackupJSON.check(byPath[userDefaultsFileName], name: userDefaultsFileName, maxBytes: BackupJSON.maxFileListBytes)
        guard let manifestData = byPath[manifestFileName],
              let manifest = try? JSONDecoder().decode(Manifest.self, from: manifestData),
              manifest.format == "concord-ios-backup", manifest.version == 1 else {
            throw NSError(domain: "ConcordiOS", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "这不是 Wayknot 或 FlClash 的备份文件（缺少清单或版本不对），未做任何改动"])
        }
        guard let defaultsData = byPath[userDefaultsFileName],
              let defaults = try? JSONDecoder().decode(UserDefaultsBackup.self, from: defaultsData) else {
            throw NSError(domain: "ConcordiOS", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "备份文件不完整（缺少应用数据），未做任何改动"])
        }
        for path in manifest.files {
            guard let data = byPath[path] else {
                throw NSError(domain: "ConcordiOS", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "备份文件不完整（缺少 \(path)），未做任何改动"])
            }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.contains(".."), !parts.contains("."), !parts.contains(""),
                  !RestoreJournal.reservedNames.contains(String(parts[0]).lowercased()) else {
                throw FlClashBackupError.damaged(path)
            }
            if path.hasSuffix(".json") {
                try BackupJSON.check(data, name: path, maxBytes: BackupJSON.maxFileListBytes, maxValues: BackupJSON.maxFileValues)
            }
        }
        if manifest.files.contains(NetworkStore.fileName), let switches = byPath[NetworkStore.fileName],
           case .failure = NetworkRouting.parseSwitches(from: switches) {
            throw FlClashBackupError.damaged(NetworkStore.fileName)
        }
        return .own(manifest: manifest, files: byPath.filter { manifest.files.contains($0.key) }, defaults: defaults)
    }

    /// What a restore reads again when it is done, so that open pages show the
    /// restored data and their next save does not write the old one.
    struct Stores {
        let settings: SettingsStore
        let theme: ThemeStore
        let proxyStyle: ProxyStyleStore
        let modules: MitmModuleStore
        var client: ConcordClient?
        /// Stores that live next to the pages.
        var others: @MainActor () -> Void = {}
    }

    /// The stores that keep what they read in memory: without this an
    /// open page shows the old values, and its next save writes them
    /// over the restored ones.
    @MainActor
    static func reloadStores(settings: SettingsStore, theme: ThemeStore, proxyStyle: ProxyStyleStore) {
        settings.reload()
        theme.reload()
        proxyStyle.reload()
        OverrideStore.shared.reload()
        SnifferStore.shared.reload()
        NtpStore.shared.reload()
        OnDemandStore.shared.reload()
        CustomProfileStore.shared.reload()
        AppCore.profileStore?.reload()
        NetworkStore.shared.refresh()
    }

    /// What a restore brings back (FlClash: 备份与恢复 -> 恢复选项）.
    enum RestoreScope: String, CaseIterable, Identifiable {
        /// Everything: all container files + all saved settings.
        case all = "恢复全部数据"
        /// Only the profiles (profiles/*.yaml + config.yaml) and the
        /// profile list: settings, theme, MITM modules and the rest
        /// stay as they are.
        case profilesOnly = "仅恢复配置"

        var id: String { rawValue }
    }

    /// Restores a backup and returns a readable summary. All or nothing: any
    /// failure puts everything back, and so does the next launch when the app
    /// is killed in the middle (see RestoreJournal).
    @MainActor
    func restore(_ backup: Loaded, scope: RestoreScope = .all, strategy: RestoreStrategy = .compatible,
                 stores: Stores) async throws -> String {
        switch backup.content {
        case .flClash(let data):
            guard data.hasDatabase || scope == .all else { throw FlClashBackupError.noData }
            return try await transaction(backup, items: [], stores: stores) { [self] container in
                let (outcome, written) = try FlClashRestore.apply(
                    data, scope: scope, strategy: strategy, container: container,
                    settings: stores.settings, theme: stores.theme, proxyStyle: stores.proxyStyle, backupStore: self)
                var text = FlClashRestore.summary(outcome, scope: scope)
                if !data.hasDatabase {
                    text += "backup.done.settingsOnly".l10n(zh: "这个备份里没有订阅、节点和规则，它们保持原样。")
                }
                if scope == .all { text += Self.switchesNote(data.files[NetworkStore.fileName] != nil) }
                return (text, written)
            }
        case .own(let manifest, let files, let defaults):
            guard backup.hasData || scope == .all else { throw FlClashBackupError.noData }
            // Without a subscription list the backup cannot stand for
            // everything the user has: only add to it.
            let strategy = backup.hasData ? strategy : .compatible
            let touched = Set(files.keys.compactMap { $0.split(separator: "/").first.map(String.init) })
            return try await transaction(backup, items: touched, stores: stores,
                                         backupConfig: files[ConfigStore.configFileName]) { container in
                (try Self.applyOwn(manifest: manifest, files: files, defaults: defaults,
                                   scope: scope, strategy: strategy, container: container),
                 files.filter { $0.key.hasPrefix("profiles/") })
            }
        }
    }

    private static func switchesNote(_ inBackup: Bool) -> String {
        inBackup ? "网络开关和其余流量已按备份恢复。"
            : "备份不含网络开关和其余流量设置，已保留本机现状，请到首页检查各网络开关和其余流量。"
    }

    /// One restore from the copy of the old data to the reconnect. `change`
    /// writes the backup and returns the summary and what must be on disk.
    /// From the copy to `commit` nothing waits, so no other work on the main
    /// actor (a switch, a finished download, a page saving) comes in between.
    @MainActor
    private func transaction(
        _ backup: Loaded, items: Set<String>, stores: Stores, backupConfig: Data? = nil,
        change: @escaping @MainActor (URL) throws -> (String, [String: Data])) async throws -> String {
        guard let container = ConfigStore.sharedContainerURL, let profileStore = AppCore.profileStore else {
            throw NSError(domain: "ConcordiOS", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "App Group 容器不可用"])
        }
        func reload() {
            Self.reloadStores(settings: stores.settings, theme: stores.theme, proxyStyle: stores.proxyStyle)
            stores.modules.reload()
            FontStore.shared.reload()
            stores.client?.reloadMode()
            stores.others()
        }
        var summary = ""
        let note = try await NetworkStore.shared.restoreExclusively(client: stores.client) {
            try ClashProviderStore.withoutWrites {
                let journal: RestoreJournal
                do {
                    // Twice: the subscription is also written as config.yaml.
                    journal = try RestoreJournal.begin(
                        container: container, items: RestoreJournal.items.union(items), newBytes: 2 * backup.bytes)
                } catch let error as RestoreJournal.Failure {
                    throw error
                } catch {
                    throw NSError(domain: "ConcordiOS", code: 6, userInfo: [
                        NSLocalizedDescriptionKey: "恢复前备份当前数据失败，未做任何改动：\(error.localizedDescription)"])
                }
                do {
                    var (text, written) = try change(container)
                    // Unfinished WireGuard jobs are about nodes of the old data.
                    UserDefaults.standard.removeObject(forKey: Self.wireGuardJobsKey)
                    reload()
                    let shared = try profileStore.writeSharedConfigForRestore(backupConfig: backupConfig)
                    written[ConfigStore.configFileName] = shared.config
                    stores.modules.writeMergedFileForRestore()
                    // Which WireGuard nodes work depends on the new config.yaml.
                    NetworkStore.shared.refresh()
                    for (path, bytes) in written
                    where (try? Data(contentsOf: container.appendingPathComponent(path))) != bytes {
                        throw FlClashBackupError.io("backup.error.notWritten".l10n(zh: "文件没有写好：%@", path))
                    }
                    try journal.commit()
                    if !shared.usable {
                        text += "backup.done.noContent".l10n(zh: "当前订阅在备份里没有可用的内容，更新它之前流量会直连。")
                    }
                    summary = text
                } catch {
                    let complete = journal.rollBack()
                    FlClashIdMap.forgetCache()
                    reload()
                    // The saved overrides may name an earlier subscription as the active one.
                    if let id = profileStore.activeCustomProfileID ?? profileStore.activeProfile?.id {
                        OverrideStore.noteActiveProfile(id)
                    }
                    throw FlClashBackupError.io(complete
                        ? "备份恢复中途失败，已回到恢复前的状态：\(error.localizedDescription)"
                        : "backup.error.rollBack".l10n(
                            zh: "备份恢复中途失败，数据还没有还原。请马上关闭并重新打开 App，它会先还原再启动：%@", error.localizedDescription))
                }
            }
            // The core reads modules better than the app does, when it runs.
            await stores.modules.refreshMergedFileOnly()
        }
        return summary + (note ?? "")
    }

    /// WireGuardApplyCoordinator's list, which lives next to its page.
    static let wireGuardJobsKey = "concord.wireGuard.applyState.v1"

    @MainActor
    private static func applyOwn(manifest: Manifest, files: [String: Data], defaults defaultsBackup: UserDefaultsBackup,
                                 scope: RestoreScope, strategy: RestoreStrategy, container: URL) throws -> String {
        /// The container files this restore replaces.
        let filesToRestore = files.keys.sorted().filter {
            scope == .all || $0 == ConfigStore.configFileName || $0.hasPrefix("profiles/")
        }
        // Override first removes what the backup covers. Things a backup
        // does not have (Tailscale's login, the certificate, usage) stay.
        if strategy == .override {
            let touched = Set(files.keys.compactMap { $0.split(separator: "/").first.map(String.init) })
            for item in scope == .all ? RestoreJournal.items.union(touched) : ["profiles", ConfigStore.configFileName] {
                let target = container.appendingPathComponent(item)
                if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            }
        }
        for path in filesToRestore {
            guard let data = files[path] else { continue }
            let target = container.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
        }
        // Restore the UserDefaults blobs (profiles-only restores
        // just the profile list). Keys missing from the backup
        // are removed ONLY for the original four keys and ONLY
        // under the override strategy: older backups predate the
        // other keys, and deleting them on a restore from an old
        // backup would wipe settings the user still has — and a
        // compatible restore keeps everything the backup does
        // not contain by definition.
        let removableKeys: Set<String> = strategy == .override ? [
            "ConcordiOS.profiles.v1", "ConcordiOS.settings.v1",
            "ConcordiOS.theme.v1", "ConcordiOS.mode.v1",
        ] : []
        for key in scope == .all ? Self.backupUserDefaultsKeys : ["ConcordiOS.profiles.v1"] {
            if let base64 = defaultsBackup.plistValues[key],
               let plistData = Data(base64Encoded: base64),
               let object = try? PropertyListSerialization.propertyList(
                   from: plistData, options: [], format: nil) {
                UserDefaults.standard.set(object, forKey: key)
            } else if let base64 = defaultsBackup.values[key],
                      let data = Data(base64Encoded: base64) {
                if defaultsBackup.stringKeys.contains(key),
                   let string = String(data: data, encoding: .utf8) {
                    UserDefaults.standard.set(string, forKey: key)
                } else {
                    UserDefaults.standard.set(data, forKey: key)
                }
            } else if removableKeys.contains(key) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let strategyNote = strategy == .compatible ? "备份里没有的数据保留原样。" : "恢复范围里的数据已按备份完全替换。"
        let date = Self.backupDateString(manifest.createdAt)
        switch scope {
        case .all:
            return "已恢复 \(filesToRestore.count) 个文件（备份于 \(date)）。\(strategyNote)各页面会自动重新加载。"
                + switchesNote(files[NetworkStore.fileName] != nil)
        case .profilesOnly:
            return "已恢复配置：\(filesToRestore.count) 个配置文件（备份于 \(date)）。\(strategyNote)设置、主题、MITM 模块等未动。"
        }
    }

    private static func backupDateString(_ epoch: TimeInterval) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: epoch))
    }

    // MARK: What "replace" deletes

    struct Deletion: Identifiable, Equatable {
        enum Kind: String, CaseIterable { case profiles, nodes, rules, scripts, modules }
        let kind: Kind
        let names: [String]
        var id: String { kind.rawValue }
    }

    /// What is here, is not in the backup, and is gone after a restore that
    /// replaces. Reads only.
    @MainActor
    static func deletions(by backup: Loaded, scope: RestoreScope) -> [Deletion] {
        guard backup.hasData else { return [] }
        func proxyName(_ raw: JSONValue) -> String {
            if case .object(let fields) = raw, case .string(let name)? = fields["name"] { return name }
            return "?"
        }
        var kept: [Deletion.Kind: Set<String>] = [:]
        var keptRaw: [JSONValue] = []
        let profiles = UserDefaults.standard.data(forKey: "ConcordiOS.profiles.v1")
            .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        let custom = CustomProfileStore.shared.profiles
        let nodes = CustomProxyStore(), rules = AddedRulesStore()
        switch backup.content {
        case .flClash(let data):
            func ids(_ kind: String, _ numbers: [Int64]) -> Set<String> {
                Set(numbers.compactMap { FlClashIdMap.stringId(forKey: kind, snowflake: $0) })
            }
            // FlClash knows no custom subscriptions: its backups leave them alone.
            kept[.profiles] = ids("profile", data.profiles.map(\.id))
                .union((data.extras.map { $0.customProfiles } ?? custom).map(\.id.uuidString))
            kept[.nodes] = data.extras?.customProxies.map { Set($0.map(\.id)) } ?? ids("proxy", data.customProxies.map(\.id))
            keptRaw = data.extras?.rawProxies ?? data.customProxies.map { FlClashJSON.jsonValue($0.definition) }
            let raws = FlClashRestore.globalRules(data, extras: data.extras)
            kept[.rules] = Set(raws.enabled + raws.disabled)
            let extend = Set(data.profiles.compactMap(\.scriptId))
            kept[.scripts] = ids("script", data.scripts.map(\.id).filter { !extend.contains($0) })
            kept[.modules] = ids("module", data.mitmModules.map(\.id))
        case .own(_, let files, let defaults):
            func list<Item: Decodable>(_ path: String) -> [Item] {
                files[path].flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
            }
            let saved = defaults.values["ConcordiOS.profiles.v1"].flatMap { Data(base64Encoded: $0) }
                .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
            kept[.profiles] = Set(saved.map(\.id.uuidString))
                .union((scope == .all ? list("custom-profiles.json") : custom).map(\.id.uuidString))
            guard scope == .all else { break }
            kept[.nodes] = Set((list("custom-proxies.json") as [CustomProxy]).map(\.id))
            keptRaw = list("custom-proxies-raw.json")
            kept[.rules] = Set(list("added-rules.json") + list("added-rules-disabled.json"))
            kept[.scripts] = Set((list("mitm/scripts/scripts.json") as [MitmScript]).map(\.id))
            kept[.modules] = Set((list("mitm-modules/modules.json") as [MitmModule]).map(\.id))
        }
        func gone(_ kind: Deletion.Kind, _ items: [(id: String, name: String)]) -> Deletion? {
            guard let kept = kept[kind] else { return nil }
            let names = items.filter { !kept.contains($0.id) }.map(\.name)
            return names.isEmpty ? nil : Deletion(kind: kind, names: names)
        }
        // Nodes in a form of their own have no id: they stay when the backup has the same.
        let raw = kept[.nodes] == nil ? [] : nodes.rawProxies.filter { !keptRaw.contains($0) }.map(proxyName)
        let formNodes = gone(.nodes, nodes.proxies.map { ($0.id, $0.name) })?.names ?? []
        return [
            gone(.profiles, profiles.map { ($0.id.uuidString, $0.name) } + custom.map { ($0.id.uuidString, $0.name) }),
            formNodes.isEmpty && raw.isEmpty ? nil : Deletion(kind: .nodes, names: formNodes + raw),
            gone(.rules, (rules.rules + rules.disabledRules).map { ($0, $0) }),
            gone(.scripts, MitmScriptStore().scripts.map { ($0.id, $0.label) }),
            gone(.modules, MitmModuleStore().modules.map { ($0.id, $0.name) }),
        ].compactMap { $0 }
    }
}

// MARK: - Limits

/// Parsed JSON takes about twenty times its size in memory, so a small file
/// can end the app. Checked before parsing.
enum BackupJSON {
    static let maxBytes = 4 << 20
    /// wayknot.json and userdefaults.json carry whole files as one string each.
    static let maxFileListBytes = 32 << 20
    static let maxValues = 200_000
    static let maxFileValues = 1_000_000

    static func check(_ data: Data?, name: String, maxBytes: Int, maxValues: Int = maxValues) throws {
        guard let data else { return }
        func refuse() -> Error {
            FlClashBackupError.damaged("backup.error.jsonTooLarge".l10n(zh: "%@ 太大，正常的备份不会这样", name))
        }
        guard data.count <= maxBytes else { throw refuse() }
        let comma = UInt8(ascii: ","), array = UInt8(ascii: "["), object = UInt8(ascii: "{")
        let values = data.withUnsafeBytes { bytes in
            bytes.reduce(0) { $1 == comma || $1 == array || $1 == object ? $0 + 1 : $0 }
        }
        guard values <= maxValues else { throw refuse() }
    }
}

// MARK: - Temporary files

/// Every temporary file with backup content: they hold passwords and private
/// keys, so they share one folder that is emptied at launch.
enum BackupFiles {
    static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("wayknot-backup-files") }

    /// Protected like the data it comes from. `complete` would make a download
    /// or a restore fail when the phone locks meanwhile.
    static func new(_ name: String) throws -> URL {
        let own = folder.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return own.appendingPathComponent(name)
    }

    static func write(_ data: Data, name: String) throws -> URL {
        let url = try new(name)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            remove(url)
            throw error
        }
        return url
    }

    /// Deletes a file made here, or the copy the file picker made for us
    /// (tmp/<app>-Inbox). Any other file is the user's and stays.
    static func remove(_ url: URL) {
        let parent = url.resolvingSymlinksInPath().deletingLastPathComponent()
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        if parent.deletingLastPathComponent().path == folder.resolvingSymlinksInPath().path {
            try? FileManager.default.removeItem(at: parent)
        } else if parent.lastPathComponent.hasSuffix("-Inbox"), parent.deletingLastPathComponent().path == temporary {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// At launch: what a killed app left behind, also from versions that wrote
    /// into the temporary folder itself. Only names this app gives.
    static func cleanLeftovers() {
        let files = FileManager.default
        try? files.removeItem(at: folder)
        let id = "[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}"
        let patterns = ["restore-undo-\(id)", "flclash-(database|restore)-\(id)\\.sqlite(-journal|-wal|-shm)?",
                        "(Wayknot|FlClash)_backup_[0-9]{4}-[0-9]{2}-[0-9]{2}\\.zip"]
        let download = UserDefaults.standard.string(forKey: "ConcordiOS.webdav.fileName").flatMap { $0.isEmpty ? nil : $0 }
        for name in (try? files.contentsOfDirectory(atPath: files.temporaryDirectory.path)) ?? [] {
            let url = files.temporaryDirectory.appendingPathComponent(name)
            let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
            if patterns.contains(where: { name.range(of: "^\($0)$", options: .regularExpression) != nil })
                || (isFile && (name == "backup.zip" || name == download)) {
                try? files.removeItem(at: url)
            }
        }
    }
}

// MARK: - What only this app stores

/// The part of a backup FlClash has no place for: home cards, disabled
/// rules, exact node forms, filters, picks, settings without a FlClash key.
/// One JSON entry in the zip, which FlClash ignores.
struct BackupExtras {
    static let entryName = "wayknot.json"

    /// Written as they are; the restore reads the first six through their stores.
    private static let fileNames = [
        "custom-proxies.json", "custom-proxies-raw.json", "filter-overrides.json", "added-rules.json",
        "added-rules-disabled.json", "extend-config.json",
        "named-filters.json", "custom-profiles.json", "custom-subscriptions.json", "clash-providers.json",
        "selections.json", "exit-targets.json",
    ]
    private static let folderNames = ["clash-providers", "custom-rule-providers"]
    private static let storeFileCount = 6

    /// Belongs to the device, is written by the restore itself, or is in
    /// config.json already (the WebDAV account, obfuscated there).
    private static let skippedKeys: Set<String> = [
        "ConcordiOS.profiles.v1", "ConcordiOS.mode.v1", "ConcordiOS.webdav.url", "ConcordiOS.webdav.username",
        "ConcordiOS.webdav.password", "ConcordiOS.webdav.fileName", "ConcordiOS.geoLastUpdate",
        "ConcordiOS.mitmCaTrustReady",
    ]
    private static var defaultsKeys: [String] {
        let own = [
            "ConcordiOS.dashboard.show.usage", "ConcordiOS.dashboard.show.today", "ConcordiOS.dashboard.show.traffic",
            "ConcordiOS.dnsSourcePreference", "ConcordiOS.editorFontSize", "ConcordiOS.editorLineWrap",
            "ConcordiOS.serviceOrder.v1", "ConcordiOS.serviceDisabled.v1", "ConcordiOS.customProfiles.selected.v1",
            "ConcordiOS.activeCustomProfile.v1", "concord.pendingSelections",
        ]
        let ordered = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix("ConcordiOS.proxyGroupOrder.") }
        return BackupStore.backupUserDefaultsKeys.filter { !skippedKeys.contains($0) } + own + ordered
    }

    private struct Stored: Codable {
        var version = 1
        /// FlClash's number of each profile -> the id used in here.
        var profileIDs: [String: String]
        var profiles: [Profile]
        var files: [String: Data]
        /// Property lists of one-element arrays; keys without a value are
        /// at the app's default.
        var defaults: [String: Data]
        var defaultsKeys: [String]
        var dialerProxy: String?
    }
    private var stored: Stored

    var profiles: [Profile] { stored.profiles }
    var dialerProxy: String? { stored.dialerProxy }
    var customProxies: [CustomProxy]? { decode("custom-proxies.json") }
    var customProfiles: [CustomProfile] { decode("custom-profiles.json") ?? [] }
    var rawProxies: [JSONValue]? { decode("custom-proxies-raw.json") }
    var filterOverrides: [String: String]? { decode("filter-overrides.json") }
    var addedRules: [String]? { decode("added-rules.json") }
    var disabledRules: [String]? { decode("added-rules-disabled.json") }
    var extendSettings: [String: ExtendSettings]? { decode("extend-config.json") }

    private func decode<Value: Decodable>(_ name: String) -> Value? {
        stored.files[name].flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    static func current(profiles: [Profile], container: URL) -> BackupExtras {
        var files: [String: Data] = [:]
        for name in fileNames { files[name] = try? Data(contentsOf: container.appendingPathComponent(name)) }
        for folder in folderNames {
            for name in FileManager.default.subpaths(atPath: container.appendingPathComponent(folder).path) ?? [] {
                files["\(folder)/\(name)"] = try? Data(contentsOf: container.appendingPathComponent("\(folder)/\(name)"))
            }
        }
        let keys = defaultsKeys
        var defaults: [String: Data] = [:]
        for key in keys {
            guard let value = UserDefaults.standard.object(forKey: key) else { continue }
            defaults[key] = try? PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0)
        }
        let ids = Dictionary(profiles.map {
            (String(FlClashIdMap.snowflake(forProfile: $0.id)), $0.id.uuidString)
        }) { $1 }
        return BackupExtras(stored: Stored(
            profileIDs: ids, profiles: profiles, files: files, defaults: defaults, defaultsKeys: keys,
            dialerProxy: TailnetSettings.load().dialerProxy))
    }

    private init(stored: Stored) { self.stored = stored }

    func json() throws -> Data { try JSONEncoder().encode(stored) }

    /// Nil when the entry is damaged or names a file it must not.
    init?(json: Data) {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: json),
              stored.files.keys.allSatisfy({ path in
                  let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                  return Self.fileNames.contains(path)
                      || (Self.folderNames.contains(String(parts[0])) && !path.contains("\\")
                          && parts.count > 1 && !parts.contains("..") && !parts.contains(""))
              }),
              Set(stored.defaults.keys).isSubset(of: stored.defaultsKeys),
              stored.defaultsKeys.allSatisfy({
                  ($0.hasPrefix("ConcordiOS.") || $0 == "concord.pendingSelections") && !Self.skippedKeys.contains($0)
              }),
              stored.files.allSatisfy({ path, data in
                  !path.hasSuffix(".json") || (try? BackupJSON.check(
                      data, name: path, maxBytes: BackupJSON.maxFileListBytes, maxValues: BackupJSON.maxFileValues)) != nil
              }) else { return nil }
        self.stored = stored
    }

    /// On another device the profiles get new ids: use those everywhere.
    func remapped() -> BackupExtras {
        var pairs: [(old: String, new: String)] = []
        for (number, old) in stored.profileIDs {
            guard let number = Int64(number) else { continue }
            let new = FlClashIdMap.uuid(forProfileSnowflake: number).uuidString
            if new != old { pairs.append((old, new)) }
        }
        guard !pairs.isEmpty else { return self }
        func text(_ value: String) -> String { pairs.reduce(value) { $0.replacingOccurrences(of: $1.old, with: $1.new) } }
        func bytes(_ value: Data) -> Data { String(data: value, encoding: .utf8).map { Data(text($0).utf8) } ?? value }
        func object(_ value: Any) -> Any {
            switch value {
            case let value as String: return text(value)
            case let value as Data: return bytes(value)
            default: return value
            }
        }
        var out = stored
        if let encoded = try? JSONEncoder().encode(stored.profiles),
           let decoded = try? JSONDecoder().decode([Profile].self, from: bytes(encoded)) { out.profiles = decoded }
        out.files = stored.files.mapValues(bytes)
        out.defaultsKeys = stored.defaultsKeys.map(text)
        out.defaults = [:]
        for (key, data) in stored.defaults {
            guard let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [Any] else { continue }
            out.defaults[text(key)] = try? PropertyListSerialization.data(
                fromPropertyList: list.map(object), format: .binary, options: 0)
        }
        return BackupExtras(stored: out)
    }

    /// The files no store of the restore writes itself.
    func writeFiles(container: URL, strategy: BackupStore.RestoreStrategy) throws {
        for name in Self.fileNames.dropFirst(Self.storeFileCount) where stored.files[name] == nil && strategy == .override {
            let target = container.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        }
        for (path, data) in stored.files where !Self.fileNames.prefix(Self.storeFileCount).contains(path) {
            let target = container.appendingPathComponent(path)
            var bytes = data
            if strategy == .compatible, Self.fileNames.contains(path), let current = try? Data(contentsOf: target) {
                bytes = Self.merge(current, data)
            }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
        }
    }

    func applyDefaults(strategy: BackupStore.RestoreStrategy) {
        for key in stored.defaultsKeys {
            if let data = stored.defaults[key],
               let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [Any], var value = list.first {
                if strategy == .compatible, ["concord.pendingSelections", "ConcordiOS.overrides.v1"].contains(key),
                   let new = value as? Data, let current = UserDefaults.standard.data(forKey: key) {
                    value = Self.merge(current, new)
                }
                UserDefaults.standard.set(value, forKey: key)
            } else if strategy == .override {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// Items the backup has win, the others stay.
    private static func merge(_ current: Data, _ backup: Data) -> Data {
        func merged(_ old: Any, _ new: Any) -> Any {
            if let old = old as? [String: Any], let new = new as? [String: Any] {
                return old.merging(new) { merged($0, $1) }
            }
            if let old = old as? [[String: Any]], let new = new as? [[String: Any]] {
                let ids = Set(new.compactMap { $0["id"] as? String })
                return old.filter { ($0["id"] as? String).map { !ids.contains($0) } ?? false } + new
            }
            return new
        }
        guard let old = try? JSONSerialization.jsonObject(with: current),
              let new = try? JSONSerialization.jsonObject(with: backup),
              let data = try? JSONSerialization.data(withJSONObject: merged(old, new)) else { return backup }
        return data
    }
}
