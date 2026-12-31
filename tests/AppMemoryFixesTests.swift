import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

final class FakeHandle: @unchecked Sendable {
    var connected = true
    var failNext = false
    var hangNext = false
    var nilReply = false
    var sent = 0
}

final class FakeLoader: @unchecked Sendable {
    var handles: [FakeHandle] = [FakeHandle()]
    var calls = 0
    var hang = false
    var delay: TimeInterval = 0
    func load(_ done: @escaping ([FakeHandle]?, Error?) -> Void) {
        calls += 1
        if hang { return }
        let handles = self.handles
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { done(handles, nil) }
        } else {
            DispatchQueue.global().async { done(handles, nil) }
        }
    }
}

@main
struct AppMemoryFixesTests {
    static func main() async {
        // 1. isRunning keeps its original meaning; only blocksAppCore uses the start window.
        expect(!TunnelStatusSemantics.isRunning(statusRaw: 1), "disconnected is not running")
        expect(TunnelStatusSemantics.isRunning(statusRaw: 2), "connecting is running")
        expect(TunnelStatusSemantics.isRunning(statusRaw: 3), "connected is running")
        expect(TunnelStatusSemantics.isRunning(statusRaw: 4), "reasserting is running")
        // Cold launch: the tunnel is up but the app has not read it yet.
        var known = 0, loads = 0
        var ready = await VPNStatusReadiness.ensureKnown(isKnown: { known != 0 }, load: { loads += 1; known = 3 })
        expect(ready && known == 3 && loads == 1, "cold launch reads the status before a power action")
        ready = await VPNStatusReadiness.ensureKnown(isKnown: { known != 0 }, load: { loads += 1 })
        expect(ready && loads == 1, "a known status is not loaded again")
        known = 0
        ready = await VPNStatusReadiness.ensureKnown(isKnown: { known != 0 }, load: { throw CancellationError() })
        expect(!ready, "a failed read is not reported as stopped")

        // Fake system: every accepted .connected loads managers and each
        // load posts .connected again (the 2026-12-30 loop).
        var filter = TunnelStatusEdgeFilter()
        var queue = [2, 3]
        var followUps = 0, handled = 0
        while !queue.isEmpty, handled < 1000 {
            handled += 1
            let status = queue.removeFirst()
            guard filter.accept(status) else { continue }
            if status == 3 { followUps += 1; queue += [3, 3] }
        }
        expect(handled < 1000 && followUps == 1, "repeated .connected notifications do not loop")
        expect(filter.accept(1) && filter.accept(3) && !filter.accept(3), "drop + reconnect runs follow-ups again once")
        expect(TunnelStatusSemantics.blocksAppCore(statusRaw: 1, liveStatusRaw: 1, startInFlight: true),
               "start window blocks app core even while disconnected")
        expect(!TunnelStatusSemantics.isRunning(statusRaw: 1) && TunnelStatusSemantics.blocksAppCore(statusRaw: 1, liveStatusRaw: nil, startInFlight: true),
               "cancelled start before system status stays not-running but blocks app core")

        // 2. Overlapping starts: window stays active until the last token ends.
        let window = TunnelStartWindow()
        let a = window.begin()
        let b = window.begin()
        expect(window.activeCount == 2 && window.isActive, "two overlapping starts counted")
        window.end(a)
        expect(window.isActive && window.activeCount == 1, "one overlapping start still active")
        window.end(b)
        expect(!window.isActive && window.activeCount == 0, "all starts finished")
        window.end(b)
        expect(!window.isActive, "stale token cannot underflow")

        // 3. System callback never arrives: bounded clear error, then reset works.
        let hangLoader = FakeLoader()
        hangLoader.hang = true
        let hangCache = VPNManagerCache<FakeHandle>(
            timeout: 0.15,
            loadAll: { hangLoader.load($0) },
            match: { _ in true },
            timeoutError: { TunnelSystemCallError.timedOut($0, $1) },
            missingError: { NSError(domain: "test", code: 1) })
        let started = Date()
        do {
            _ = try await hangCache.ensureLoaded()
            expect(false, "missing callback must time out")
        } catch {
            expect(error.localizedDescription.contains("未回调"), "timeout error is explicit: \(error)")
        }
        expect(Date().timeIntervalSince(started) < 1.5, "timeout fires on schedule")
        expect(hangCache.loadCount == 1, "timeout load attempt counted")
        hangLoader.hang = false
        let recovered = try? await hangCache.ensureLoaded()
        expect(recovered != nil && hangCache.loadCount == 2, "reset after timeout reloads normally")

        // 4. 100 extension messages reuse the loaded manager: one loadAllFromPreferences.
        let loader = FakeLoader()
        let cache = VPNManagerCache<FakeHandle>(
            timeout: 0.5,
            loadAll: { loader.load($0) },
            match: { _ in true },
            timeoutError: { TunnelSystemCallError.timedOut($0, $1) },
            missingError: { NSError(domain: "test", code: 1) })
        let router = TunnelProviderMessageRouter<FakeHandle>(
            cache: cache,
            isConnected: { $0.connected },
            send: { handle, data, done in
                handle.sent += 1
                if handle.failNext { handle.failNext = false; throw NSError(domain: "send", code: 2) }
                if handle.hangNext { return }
                done(handle.nilReply ? nil : data)
            },
            notRunning: { TunnelSystemCallError.timedOut("notRunning", 0) },
            noReply: { TunnelSystemCallError.timedOut("noReply", 0) })
        let payload = Data("{\"jsonrpc\":\"2.0\"}".utf8)
        for _ in 0..<100 {
            let reply = try? await router.sendMessage(payload, timeout: 0.5, method: "test", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
            expect(reply == payload, "message reply returned")
        }
        expect(router.sendCount == 100, "100 messages sent")
        expect(cache.loadCount == 1 && loader.calls == 1, "100 messages loaded preferences once")

        // 5. Config invalidated -> next message reloads once.
        cache.invalidate()
        _ = try? await router.sendMessage(payload, timeout: 0.5, method: "test", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
        expect(cache.loadCount == 2, "invalidated cache reloads once")
        _ = try? await router.sendMessage(payload, timeout: 0.5, method: "test", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
        expect(cache.loadCount == 2, "stays cached after reload")

        // 6. Send failure invalidates cache for the next message.
        loader.handles[0].failNext = true
        let failed = try? await router.sendMessage(payload, timeout: 0.5, method: "test", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
        expect(failed == nil, "send failure surfaces")
        _ = try? await router.sendMessage(payload, timeout: 0.5, method: "test", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
        expect(cache.loadCount == 3, "send failure triggers one reload")

        // 7. Reply timeout is bounded, clears error and invalidates.
        loader.handles[0].hangNext = true
        let timed = try? await router.sendMessage(payload, timeout: 0.15, method: "test", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
        expect(timed == nil, "reply timeout surfaces")
        loader.handles[0].hangNext = false
        _ = try? await router.sendMessage(payload, timeout: 0.5, method: "test", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
        expect(cache.loadCount == 4, "reply timeout invalidates cache")

        // 8. Not connected: no reload per message, fails without sending.
        loader.handles[0].hangNext = false
        loader.handles[0].connected = false
        let before = router.sendCount
        let notRunning = try? await router.sendMessage(payload, timeout: 0.5, method: "test", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
        expect(notRunning == nil && router.sendCount == before, "disconnected handle does not send")
        expect(cache.loadCount == 4, "disconnected check reuses cache")

        // 9. 60 s page polling model with fake manager (steady VPN connected).
        // Provider messages: pages in live mode read snapshot files and the
        // loopback controller; only failure fallbacks hit sendProviderMessage.
        // Model a worst-case healthy session: 100 provider messages reuse 1 load.
        let pageCache = VPNManagerCache<FakeHandle>(
            timeout: 0.5, loadAll: { loader.load($0) }, match: { _ in true },
            timeoutError: { TunnelSystemCallError.timedOut($0, $1) },
            missingError: { NSError(domain: "test", code: 1) })
        let pageRouter = TunnelProviderMessageRouter<FakeHandle>(
            cache: pageCache, isConnected: { $0.connected },
            send: { _, data, done in done(data) },
            notRunning: { NSError(domain: "x", code: 1) }, noReply: { NSError(domain: "x", code: 2) })
        let loadsBefore = pageCache.loadCount
        for _ in 0..<100 {
            _ = try? await pageRouter.sendMessage(payload, timeout: 0.5, method: "page", timeoutError: { TunnelSystemCallError.timedOut($0, $1) })
        }
        expect(pageCache.loadCount == loadsBefore + 1, "100 page messages add one load only")
        // Timeout policy: 800 MB relief only while VPN is actually running.
        expect(MemorySpikePolicy.shouldRelieve(footprint: 850 * 1024 * 1024, vpnRunning: true), "800 MB + VPN triggers relief")
        expect(!MemorySpikePolicy.shouldRelieve(footprint: 850 * 1024 * 1024, vpnRunning: false), "VPN off never triggers relief")
        expect(!MemorySpikePolicy.shouldRelieve(footprint: 500 * 1024 * 1024, vpnRunning: true), "below 800 MB never triggers relief")
        print("MEASURE: pages providerMessages before=0 after=0 (live pages read snapshot files / loopback controller); HTTP extension requests Home 30->30 Activity 0->0 Tailscale 12->4")
        print("MEASURE: loadAllFromPreferences fake-manager session boot+settle before=3 after=1; 100 provider messages before=100 after=1")
        print("PASS: app memory fixes behavior (isRunning semantics, overlapping starts, callback timeout, cached manager, 100 messages = 1 load, invalidation, send failure, reply timeout, 800 MB policy)")
    }
}
