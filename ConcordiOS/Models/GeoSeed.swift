import Foundation

// MARK: - GeoSeed: pre-seed the core's geo databases with URLSession
//
// Why this exists (v0.2.33, IMG_1132): the delay test failed in
// config.apply with "can't download MMDB: invalid peer certificate:
// ... certificate verify failed: UnknownIssuer". The core downloads
// a missing geo database itself, over its own TLS client (rustls,
// upstream crates/engine/src/resources.rs GeoUpdater::download_missing
// via TunnelFetcher), and that client rejects some network's
// MITM certificate. URLSession uses the iOS system trust store
// instead, so the same file downloads here where the core's cannot.
//
// v0.2.35: the URLSession download ALSO fails on the user's network
// (custom CA not in the iOS system trust store / github blocked), so
// the three files now ship inside the IPA (ConcordiOS/Resources/Geo,
// registered as app-target bundle resources) and the bundle copy is
// tried FIRST; the network download is only a fallback for a build
// whose bundle lacks a file. The bundle copy is deliberately NOT
// gated by the 10-minute cool-down: a stale cool-down written by a
// v0.2.34 download failure must not block files that are already on
// the device. Only the network download is cool-down-gated.
//
// What the core needs (upstream crates/config/src/keys.rs
// geox_defaults, crates/rules/src/geo/mod.rs GeoStore):
//   geoip.metadb  <- https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb
//   GeoSite.dat   <- .../latest/geosite.dat
//   ASN.mmdb      <- .../latest/GeoLite2-ASN.mmdb
// The files live directly in the core home dir (the dir passed to
// core.init; upstream crates/engine/src/engine.rs sets the GeoStore
// dir to home.root()). GeoStore::path matches the names above
// case-insensitively, so these exact default names are what to write.
// The BUNDLE names differ for two files (upstream release file
// names): geosite.dat -> GeoSite.dat, GeoLite2-ASN.mmdb -> ASN.mmdb.
// geoip.metadb is spelled the same in both places.
//
// When the download happens (upstream crates/engine/src/apply.rs
// compile_program): ONLY when a rule needs a file that is missing
// (GEOIP rules need the MMDB — every generated config has
// "GEOIP,CN,DIRECT" — GEOSITE rules need GeoSite.dat) or invalid,
// and then the failure is FATAL to config.apply. A file already on
// disk is loaded from disk and no download runs at all, so seeding
// once is enough. IP-ASN rules are different: a missing ASN.mmdb is
// deferred (fetched in the background after apply answers), so ASN
// is never what fails a boot — it is seeded here anyway so the
// background fetch never has to run. Auto-update is ON by default
// (v0.2.43 C3: upstream FlClash flipped the default, fork 1b2ea11;
// pinned core General.geo_auto_update itself is still false and only
// follows the client's overlay) and only re-downloads files already
// in use, so a failed update never replaces the seeded files —
// GeoUpdater::update logs the error and keeps the old file.
//
// Both cores are seeded: the app core's home (AppCore.ensureStarted,
// app-private) and the extension core's home (the App Group
// container root, PacketTunnelProvider.bootCore — and, opportunistically,
// from the app process too, so a VPN start finds the files already
// there). No TLS verification is disabled anywhere: URLSession
// validates the server certificate against the system trust store,
// exactly as Safari would; if that fails too, the failure is
// reported honestly instead of faking a latency.
//
// This file is Foundation-only and is compiled into BOTH targets
// (ConcordiOS app + PacketTunnel extension); it references no
// app-only type, so the same file can be registered in both. The
// extension's own bundle has no geo files; it reads the ones of the
// app that contains it, so it needs no network either.
//
// A file that is present but damaged is worse than a missing one: the
// core only finds out inside config.apply and then downloads it while
// holding its state lock, for up to 90 s (GEO_TIMEOUT) — longer than a
// VPN start may take — and again on every start. So "present" is not
// enough: a file has to pass the core's own checks (GeoFileCheck),
// otherwise it is replaced like a missing one.

enum GeoSeed {

    /// One geo database: the file name the core looks for on disk,
    /// the file name it ships under in the app bundle (v0.2.35 —
    /// two of the three differ from the core names), and the URL
    /// the core itself would download it from.
    struct Spec {
        let fileName: String
        let bundleFileName: String
        let url: URL
    }

    /// The three geo files, in the order that matters: the MMDB
    /// first (it is the one that fails config.apply), then GeoSite
    /// (also fatal when a GEOSITE rule needs it), then ASN
    /// (deferred, never fatal — seeded for completeness).
    static let files: [Spec] = [
        Spec(fileName: "geoip.metadb", bundleFileName: "geoip.metadb", url: URL(string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb")!),
        Spec(fileName: "GeoSite.dat", bundleFileName: "geosite.dat", url: URL(string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat")!),
        Spec(fileName: "ASN.mmdb", bundleFileName: "GeoLite2-ASN.mmdb", url: URL(string: "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb")!),
    ]

    /// The file config.apply cannot live without (GEOIP,CN,DIRECT).
    static let mmdbFileName = "geoip.metadb"

    /// A download that fails is not retried for this long (a file in
    /// the home dir records the retry-after time). Without it, every
    /// VPN start / delay-test tap on a network where the download
    /// cannot succeed would burn a full set of timeouts first.
    static let cooldownSeconds: TimeInterval = 600

    /// Loose sanity floor for a downloaded database: catches empty
    /// bodies and HTML error/block pages without pretending to know
    /// the exact size of each database. The core itself validates
    /// the bytes on load (upstream GeoStore::validate), so a bad file
    /// that slips past here is still rejected honestly at apply.
    static let minimumBytes = 100_000

    private static let cooldownFileName = ".geo-seed-cooldown"

    struct Failure {
        let file: String
        let error: Error
    }

    struct Report {
        var seeded: [String] = []
        var alreadyPresent: [String] = []
        var failures: [Failure] = []
        /// Files not attempted because a recent failure is still in
        /// its cool-down window.
        var skippedByCooldown: [String] = []
    }

    /// The core will load this file from `home` instead of downloading it.
    static func isUsable(_ fileName: String, in home: URL) -> Bool {
        GeoFileCheck.isUsable(home.appendingPathComponent(fileName))
    }

    /// The files whose absence or damage makes config.apply download, and fail with it.
    static func unusableRequired(in home: URL) -> [String] {
        files.map(\.fileName).filter { $0 != "ASN.mmdb" && !isUsable($0, in: home) }
    }

    /// Where the shipped files are: this bundle, and for the extension
    /// (App.app/PlugIns/X.appex) the app around it.
    static func bundleDirectories(of bundle: URL) -> [URL] {
        guard bundle.pathExtension == "appex" else { return [bundle] }
        return [bundle, bundle.deletingLastPathComponent().deletingLastPathComponent()]
    }

    /// Seeds every missing or damaged geo file into `home` (the core home
    /// dir), bundle FIRST, network download only as a fallback.
    /// Usable files already on disk are left alone — including stale
    /// ones; GeoIP staleness is harmless for routing and the delay
    /// test, and the core's own auto-update (when the profile
    /// enables it) refreshes them later. Best-effort by design: the
    /// caller decides what a missing file means (AppCore throws a
    /// geoSeedFailed with the real reason; the extension proceeds
    /// and lets config.apply report the core's own error).
    /// `ignoreCooldown` bypasses the cool-down gate on the network
    /// fallback — used only by the Proxies banner's retry tap, i.e.
    /// the user explicitly asking to try again now.
    static func ensureGeoFiles(in home: URL, perFileTimeout: TimeInterval = 30, ignoreCooldown: Bool = false,
                               bundles: [URL] = bundleDirectories(of: Bundle.main.bundleURL)) async -> Report {
        var report = Report()
        var missing: [Spec] = []
        for spec in files {
            if isUsable(spec.fileName, in: home) { report.alreadyPresent.append(spec.fileName) } else { missing.append(spec) }
        }
        guard !missing.isEmpty else { return report }
        // Bundle first (v0.2.35): the IPA ships the three files, so
        // a network that blocks github / rejects some CA no
        // longer matters. NOT cool-down-gated: a stale cool-down
        // from an earlier download failure must not block files
        // that are already on the device.
        var stillMissing: [Spec] = []
        for spec in missing {
            do {
                if try copyFromBundle(spec, bundles: bundles, to: home) {
                    report.seeded.append(spec.fileName)
                } else {
                    // No such file in the bundle — fall through to
                    // the download below.
                    stillMissing.append(spec)
                }
            } catch {
                // The bundle HAS the file but it is unreadable or
                // fails validation: that is a packaging problem, so
                // it is reported honestly and NOT masked by a
                // download — the download is only a fallback for a
                // bundle copy that is missing.
                report.failures.append(Failure(file: spec.fileName, error: error))
            }
        }
        missing = stillMissing
        guard !missing.isEmpty else { return report }
        // Network fallback, cool-down-gated as before: without it,
        // every VPN start / delay-test tap on a network where the
        // download cannot succeed would burn a full set of timeouts
        // first. The banner retry passes ignoreCooldown.
        if !ignoreCooldown, let retryAfter = cooldownRetryAfter(in: home), retryAfter > Date() {
            report.skippedByCooldown = missing.map(\.fileName)
            return report
        }
        var anyDownloadFailure = false
        for spec in missing {
            do {
                try await download(spec, to: home, timeout: perFileTimeout)
                report.seeded.append(spec.fileName)
            } catch {
                anyDownloadFailure = true
                report.failures.append(Failure(file: spec.fileName, error: error))
            }
        }
        if anyDownloadFailure {
            writeCooldown(in: home)
        } else {
            try? FileManager.default.removeItem(at: home.appendingPathComponent(cooldownFileName))
        }
        return report
    }

    /// Deletes the cool-down marker in `home`, so the next
    /// ensureGeoFiles call retries the network download at once.
    /// Used by the Proxies banner's retry tap (ProxyStore).
    static func clearCooldown(in home: URL) {
        try? FileManager.default.removeItem(at: home.appendingPathComponent(cooldownFileName))
    }

    // MARK: - Bundle copy

    /// Copies one geo file from the app bundle into `home`.
    /// Returns false when the bundle has no such file — the caller then falls
    /// back to the network download. Throws when the bundle HAS the
    /// file but it cannot be read or fails the same validation as
    /// the download path; the caller reports
    /// that honestly instead of downloading over it.
    private static func copyFromBundle(_ spec: Spec, bundles: [URL], to home: URL) throws -> Bool {
        guard let url = bundles.map({ $0.appendingPathComponent(spec.bundleFileName) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return false }
        guard GeoFileCheck.isUsable(url) else { throw SeedError.bundleInvalid(spec.bundleFileName) }
        // A file copy, not Data: the extension has little memory to spare.
        try install(fileName: spec.fileName, in: home) { try FileManager.default.copyItem(at: url, to: $0) }
        return true
    }

    /// Atomic install shared by the bundle copy and the download:
    /// a partial file must never look like a present file (the core
    /// mmaps the file read-only on load, so it must be complete
    /// before it appears at its real name).
    private static func install(fileName: String, in home: URL, write: (URL) throws -> Void) throws {
        let temp = home
            .appendingPathComponent(".geo-seed-\(fileName).tmp-\(UUID().uuidString)")
        let dest = home.appendingPathComponent(fileName)
        do {
            try write(temp)
            guard GeoFileCheck.isUsable(temp, as: fileName) else { throw SeedError.damaged }
            // Another seeder (app + extension racing the same App Group
            // home) or the core's updater got there first: its file wins.
            if isUsable(fileName, in: home) {
                try? FileManager.default.removeItem(at: temp)
                return
            }
            // rename replaces a damaged file in one step; a core that has
            // the old one mapped keeps it.
            guard rename(temp.path, dest.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    // MARK: - Download

    private enum SeedError: LocalizedError {
        case badStatus(Int)
        case htmlResponse
        case tooSmall(Int)
        case damaged
        /// The app bundle HAS the file but it cannot be read or fails
        /// the core's checks — a packaging problem, not
        /// a network one, so it is reported as such.
        case bundleInvalid(String)

        var errorDescription: String? {
            switch self {
            case .badStatus(let status):
                return "服务器返回 HTTP \(status)"
            case .htmlResponse:
                return "服务器返回了网页而不是数据库文件"
            case .tooSmall(let bytes):
                return "下载的文件只有 \(bytes) 字节，不完整"
            case .damaged:
                return "下载的文件不完整或已损坏"
            case .bundleInvalid(let file):
                return "应用自带的数据库文件 \(file) 不完整或已损坏"
            }
        }
    }

    private static func download(_ spec: Spec, to home: URL, timeout: TimeInterval) async throws {
        // Ephemeral session: no cache (a cached error page must never
        // pose as a database), default trust evaluation against the
        // iOS system trust store — nothing here skips certificate
        // checks. The resource timeout bounds a stalled download.
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: spec.url)
        guard let http = response as? HTTPURLResponse else {
            throw SeedError.badStatus(-1)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw SeedError.badStatus(http.statusCode)
        }
        if http.mimeType == "text/html" {
            throw SeedError.htmlResponse
        }
        guard data.count >= minimumBytes else {
            throw SeedError.tooSmall(data.count)
        }
        try install(fileName: spec.fileName, in: home) { try data.write(to: $0) }
    }

    // MARK: - Cool-down marker

    private static func cooldownRetryAfter(in home: URL) -> Date? {
        guard let text = try? String(
            contentsOf: home.appendingPathComponent(cooldownFileName), encoding: .utf8),
              let epoch = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return Date(timeIntervalSince1970: epoch)
    }

    private static func writeCooldown(in home: URL) {
        let retryAfter = Date().addingTimeInterval(cooldownSeconds).timeIntervalSince1970
        try? String(retryAfter).write(
            to: home.appendingPathComponent(cooldownFileName),
            atomically: true, encoding: .utf8)
    }
}

// MARK: - The core's checks

/// The checks the core makes before it uses a geo file (upstream crates/rules/src/geo: maxminddb
/// Reader::from_source, dat::validate_site_reader). The file is mapped, not read into memory.
enum GeoFileCheck {
    static func isUsable(_ url: URL, as fileName: String? = nil) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), !data.isEmpty else { return false }
        let isSite = (fileName ?? url.lastPathComponent).lowercased().hasSuffix(".dat")
        return data.withUnsafeBytes { isSite ? isGeoSite($0) : isMMDB($0) }
    }

    /// GeoSite.dat: a list of categories, each `0x0A length (0x0A length name …)`. Walked to the
    /// end, so a file cut off anywhere is noticed; the core needs the category "cn".
    static func isGeoSite(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var at = 0, hasCN = false
        func varint() -> Int? {
            var value: UInt64 = 0
            for shift in stride(from: UInt64(0), to: 63, by: 7) {
                guard at < bytes.count else { return nil }
                let byte = bytes[at]
                at += 1
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return Int(value) }
            }
            return nil
        }
        while at < bytes.count {
            guard bytes[at] == 0x0A else { return false }
            at += 1
            guard let length = varint(), length > 0, length <= bytes.count - at else { return false }
            let end = at + length
            guard bytes[at] == 0x0A else { return false }
            at += 1
            guard let name = varint(), at <= end, name <= end - at else { return false }
            if name == 2, bytes[at] | 0x20 == 0x63, bytes[at + 1] | 0x20 == 0x6E { hasCN = true }
            at = end
        }
        return hasCN
    }

    /// MMDB: the metadata at the end of the file (within its last 128 KiB, by the format) must
    /// name a search tree that fits in front of it.
    static func isMMDB(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let marker: [UInt8] = [0xAB, 0xCD, 0xEF] + Array("MaxMind.com".utf8)
        var start = bytes.count - marker.count
        let lowest = max(0, start - 128 * 1024)
        while start >= lowest, !(bytes[start] == marker[0] && bytes[start..<start + marker.count].elementsEqual(marker)) { start -= 1 }
        guard start >= lowest else { return false }
        var metadata = MetadataReader(bytes: bytes, at: start + marker.count)
        guard let numbers = metadata.topLevelNumbers(),
              let nodes = numbers["node_count"], let bits = numbers["record_size"], [24, 28, 32].contains(bits) else { return false }
        // The tree, then 16 zero bytes, then the data.
        return nodes <= UInt64(bytes.count) && nodes * bits / 4 + 16 <= UInt64(start)
    }

    /// Just enough of the MMDB data format to read the numbers in the metadata map.
    private struct MetadataReader {
        let bytes: UnsafeRawBufferPointer
        var at: Int
        private enum Value { case text(String), number(UInt64), other }

        mutating func topLevelNumbers() -> [String: UInt64]? {
            guard let (type, count) = control(), type == 7 else { return nil }
            var numbers: [String: UInt64] = [:]
            for _ in 0..<count {
                guard case .text(let key)? = value(depth: 0), let item = value(depth: 0) else { return nil }
                if case .number(let number) = item { numbers[key] = number }
            }
            return numbers
        }

        private mutating func byte() -> Int? {
            guard at < bytes.count else { return nil }
            defer { at += 1 }
            return Int(bytes[at])
        }

        private mutating func control() -> (type: Int, size: Int)? {
            guard let first = byte() else { return nil }
            var type = first >> 5
            if type == 0 {
                guard let extended = byte() else { return nil }
                type = extended + 7
            }
            var size = first & 0x1F
            if size >= 29 {
                let extra = size - 28
                var more = 0
                for _ in 0..<extra {
                    guard let next = byte() else { return nil }
                    more = more << 8 | next
                }
                size = [29, 285, 65821][extra - 1] + more
            }
            return (type, size)
        }

        private mutating func value(depth: Int) -> Value? {
            guard depth < 8, let (type, size) = control() else { return nil }
            switch type {
            case 7, 11: // map, array
                for _ in 0..<(type == 7 ? size * 2 : size) where value(depth: depth + 1) == nil { return nil }
                return .other
            case 14: return .other // a boolean is its size
            case 1: return nil // no pointers in metadata
            default:
                guard size <= bytes.count - at else { return nil }
                defer { at += size }
                if type == 2 { return .text(String(decoding: bytes[at..<at + size], as: UTF8.self)) }
                guard [5, 6, 9].contains(type), size <= 8 else { return .other }
                return .number(bytes[at..<at + size].reduce(0) { $0 << 8 | UInt64($1) })
            }
        }
    }
}
