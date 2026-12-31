import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct CustomProxySaveFailureTests {
    static func main() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("custom-proxy-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        ConfigStore.home = home

        let store = CustomProxyStore()
        store.proxies = [CustomProxy(name: "one", type: "ss", server: "example.com", port: 443)]

        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .customProxyStoreDidChange, object: nil, queue: nil) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        try store.save()
        expect(notifications == 1, "successful save posts one change notification")
        let savedURL = ConfigStore.sharedFileURL(name: ConfigStore.customProxiesFileName)!
        let firstSaved = try JSONDecoder().decode([CustomProxy].self, from: Data(contentsOf: savedURL))
        expect(firstSaved.count == 1 && firstSaved[0].name == "one", "first save landed on disk")

        // Make the target directory un-creatable (a regular file in its place).
        let blocked = home.appendingPathComponent("blocked")
        FileManager.default.createFile(atPath: blocked.path, contents: Data("x".utf8))
        ConfigStore.home = blocked
        store.proxies.append(CustomProxy(name: "two", type: "ss", server: "example.com", port: 443))

        var threw = false
        do {
            try store.save()
        } catch {
            threw = true
        }
        expect(threw, "write failure must throw so the form can keep its content and show an error")
        expect(notifications == 1, "failed save must not post the changed notification")
        expect(store.proxies.contains(where: { $0.name == "two" }),
               "unsaved in-memory content is not silently reloaded over")

        // Manual WireGuard save propagates the write failure and rolls back memory.
        let manual = CustomProxy(name: "wg-new", type: "wireguard", server: "vpn.example", port: 51820,
                                 wgIp: "10.8.0.2/32", wgAllowedIps: ["10.8.0.0/24"])
        let result = await CustomProxyStore.saveManualWireGuardNode(manual, in: store) {
            .success(warnings: [])
        }
        if case .success = result {
            expect(false, "manual save must fail when disk write fails")
        }
        expect(!store.proxies.contains(where: { $0.name == "wg-new" }),
               "failed manual save restores in-memory proxies")
        print("PASS: custom proxy save failure throws, skips notification and rolls back")
    }
}
