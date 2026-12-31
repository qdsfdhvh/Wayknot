import Foundation

// Run by tools/test_geo_seed.py. Never downloads: every home starts inside the cool-down.

var failures = 0
func check(_ ok: Bool, _ label: String) {
    print(ok ? "ok   \(label)" : "FAIL \(label)")
    if !ok { failures += 1 }
}

let shipped = URL(fileURLWithPath: CommandLine.arguments[1])
let scratch = URL(fileURLWithPath: CommandLine.arguments[2])
let fm = FileManager.default

func home(_ files: [String: Data] = [:]) -> URL {
    let url = scratch.appendingPathComponent(UUID().uuidString)
    try! fm.createDirectory(at: url, withIntermediateDirectories: true)
    try! String(Date().timeIntervalSince1970 + 600).write(to: url.appendingPathComponent(".geo-seed-cooldown"), atomically: true, encoding: .utf8)
    for (name, data) in files { try! data.write(to: url.appendingPathComponent(name)) }
    return url
}
func bytes(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }
let good = Dictionary(uniqueKeysWithValues: GeoSeed.files.map { ($0.fileName, bytes(shipped.appendingPathComponent($0.bundleFileName))) })
func isGood(_ name: String, _ home: URL) -> Bool { bytes(home.appendingPathComponent(name)) == good[name]! }
func inode(_ url: URL) -> Int { (try? fm.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int) ?? -1 }

@main struct Main {
    static func main() async {
        // 1. A damaged file is replaced by the shipped one, without the network.
        let half = good.mapValues { $0.prefix($0.count / 2) }
        let damage: [(String, (String) -> Data)] = [
            ("cut in half", { Data(half[$0]!) }), ("last byte missing", { good[$0]!.dropLast() }), ("empty", { _ in Data() }),
            ("zeros", { Data(count: good[$0]!.count) }),
            ("a web page", { _ in Data(String(repeating: "<html>blocked</html>", count: 20_000).utf8) }),
            ("start missing", { good[$0]!.dropFirst(good[$0]!.count / 2) })]
        for (label, make) in damage {
            let dir = home(Dictionary(uniqueKeysWithValues: good.keys.map { ($0, make($0)) }))
            let report = await GeoSeed.ensureGeoFiles(in: dir, bundles: [shipped])
            for name in good.keys.sorted() {
                // The metadata of an MMDB ends the file; its last byte is inside a text or number.
                check(isGood(name, dir), "\(name), \(label): replaced by the shipped file")
            }
            check(report.failures.isEmpty && report.skippedByCooldown.isEmpty, "\(label): nothing left to download")
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            check(!names.contains { $0.contains(".tmp-") }, "\(label): no temporary file left")
        }

        // 2. Usable files are left alone, also when they are not the shipped ones.
        let cn = Data([0x0A, 6, 0x0A, 2, 0x43, 0x4E, 0x12, 0])
        let updated = home(good.merging(["GeoSite.dat": cn, "geoip.metadb": good["ASN.mmdb"]!]) { $1 })
        let before = good.keys.map { inode(updated.appendingPathComponent($0)) }
        let kept = await GeoSeed.ensureGeoFiles(in: updated, bundles: [shipped])
        check(kept.alreadyPresent.count == 3 && kept.seeded.isEmpty, "usable files count as present")
        check(before == good.keys.map { inode(updated.appendingPathComponent($0)) }, "usable files are not rewritten")

        // 3. The extension finds the files of the app around it.
        let app = scratch.appendingPathComponent("Fake.app")
        let appex = app.appendingPathComponent("PlugIns/Fake.appex")
        try! fm.createDirectory(at: appex, withIntermediateDirectories: true)
        for spec in GeoSeed.files { try! fm.copyItem(at: shipped.appendingPathComponent(spec.bundleFileName), to: app.appendingPathComponent(spec.bundleFileName)) }
        let first = home()
        _ = await GeoSeed.ensureGeoFiles(in: first, bundles: GeoSeed.bundleDirectories(of: appex))
        check(good.keys.allSatisfy { isGood($0, first) }, "the extension seeds from the app around it")
        check(GeoSeed.bundleDirectories(of: app) == [app], "the app uses its own bundle")

        // 4. Nothing usable anywhere: the failure names the files, and still counts as a timeout.
        let broken = home(half.mapValues { Data($0) })
        let none = await GeoSeed.ensureGeoFiles(in: broken, bundles: [scratch.appendingPathComponent("nothing")])
        check(none.skippedByCooldown.count == 3 && none.alreadyPresent.isEmpty, "damaged files are not reported as present")
        let unusable = GeoSeed.unusableRequired(in: broken)
        check(unusable == ["geoip.metadb", "GeoSite.dat"], "both files the start needs are named")
        let timeout = TunnelBootError.stepTimedOut(step: "config.apply", seconds: 45, attempt: 1)
        let told = TunnelBootError.explain(timeout, unusableGeo: unusable)
        check(told.localizedDescription.contains("geoip.metadb") && told.localizedDescription.contains("GeoSite.dat"), "the error names the files")
        check(TunnelBootError.isTimeout(told), "the process is still replaced after a timeout")
        struct CoreError: LocalizedError { let errorDescription: String? }
        let refused = TunnelBootError.explain(CoreError(errorDescription: "can't download MMDB: refused"), unusableGeo: unusable)
        check(refused.localizedDescription.contains("geoip.metadb") && !TunnelBootError.isTimeout(refused), "a refused download is not a timeout")
        check(TunnelBootError.explain(CoreError(errorDescription: "bad rule"), unusableGeo: unusable) is CoreError, "another config error stays")
        check(TunnelBootError.explain(timeout, unusableGeo: []) as? TunnelBootError == timeout, "with good files a timeout stays a timeout")
        check(TunnelBootError.explain(TunnelBootError.cancelled, unusableGeo: unusable) as? TunnelBootError == .cancelled, "a cancelled start stays cancelled")

        // 5. A damaged shipped file is not installed.
        let badBundle = home(Dictionary(uniqueKeysWithValues: GeoSeed.files.map { ($0.bundleFileName, Data(half[$0.fileName]!)) }))
        let target = home()
        let bad = await GeoSeed.ensureGeoFiles(in: target, bundles: [badBundle])
        check(bad.failures.count == 3 && !fm.fileExists(atPath: target.appendingPathComponent("geoip.metadb").path), "a damaged shipped file is reported, not installed")

        // 6. Categories without "cn" are what the core refuses too.
        check(!GeoFileCheck.isUsable(home(["GeoSite.dat": Data([0x0A, 6, 0x0A, 2, 0x55, 0x53, 0x12, 0])]).appendingPathComponent("GeoSite.dat")), "a GeoSite without cn is not usable")
        exit(failures == 0 ? 0 : 1)
    }
}
