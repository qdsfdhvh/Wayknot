import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

final class AsyncGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var open: Bool
    init(open: Bool = false) { self.open = open }
    func wait() async {
        if open { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        open = true
        continuation?.resume()
        continuation = nil
    }
    func reset(open: Bool) {
        self.open = open
        continuation = nil
    }
}

// The stub class below receives the production applyLiveToggleOutcome method
// verbatim from ProxyStore.swift so the live-outcome rules are exercised on
// the real code, not a copy.
@MainActor
final class ProxyStoreOutcomeHarness {
    var isRunning = false
    var lastError: String?
    var startError: String?
    var errorNoticeRevision = 0
}

@main
struct StopFixTests {
    @MainActor
    static func main() async {
        // Item 1: cancellation clears the zombie notice; only a real failure
        // sets the final error; a successful restart cancelled by a user stop
        // clears the notice.
        expect(!ZombieRestartGate.startSucceeded(canAutoStart: false),
               "cancelled successful restart must clear zombie notice")
        expect(ZombieRestartGate.startSucceeded(canAutoStart: true),
               "running restart proceeds normally")
        expect(!ZombieRestartGate.shouldReportFinalError(cancelled: true),
               "startCancelled must not become the final zombie error")
        expect(ZombieRestartGate.shouldReportFinalError(cancelled: false),
               "real start failure must become the final zombie error")

        // Item 5: each error occurrence gets a fresh revision even with the
        // same text; an old timer cannot clear a newer identical error.
        var tracker = ErrorNoticeTracker()
        tracker.show("同一个错误")
        let firstRevision = tracker.revision
        expect(firstRevision == 1, "first error revision is 1")
        tracker.show("同一个错误")
        expect(tracker.revision == 2 && tracker.revision != firstRevision,
               "repeated identical error gets a new revision")
        expect(!tracker.autoDismiss(revision: firstRevision),
               "old timer revision must not clear new error")
        expect(tracker.message == "同一个错误", "new identical error survives old timer")
        expect(tracker.autoDismiss(revision: tracker.revision),
               "current timer revision clears its own error")
        expect(tracker.message == nil, "current error cleared by own timer")

        // Item 2: stop outcome follows the real tunnel state.
        let manager = TunnelManager.shared
        let stopMessage = "proxy.vpn.stopFailed".l10n
        manager.reset()

        // Stop succeeds.
        manager.isRunning = true
        manager.stopLeavesRunning = false
        let stopped = await VPNPowerController.stop()
        expect(stopped == .stopped, "successful stop reports stopped: \(stopped)")
        expect(!manager.isRunning, "successful stop leaves tunnel stopped")

        // Cold launch with the tunnel up: the status is not read yet.
        manager.reset()
        manager.status = .invalid
        manager.systemRunning = true
        let coldStop = await VPNPowerController.stop()
        expect(coldStop == .stopped && manager.stopCalls == 1 && !manager.isRunning,
               "cold-launch off stops the tunnel: \(coldStop), stops \(manager.stopCalls)")
        manager.reset()
        manager.status = .invalid
        manager.systemRunning = true
        let coldToggle = await VPNPowerController.toggle()
        expect(coldToggle == .stopped && manager.startCalls == 0, "cold-launch toggle stops a running tunnel: \(coldToggle)")
        manager.reset()
        manager.status = .invalid
        let unreadable = await VPNPowerController.stop()
        expect(unreadable == .failed(stopMessage), "unreadable status is not reported as stopped: \(unreadable)")

        // Stop timeout while the tunnel is still connected/connecting.
        manager.reset()
        manager.isRunning = true
        manager.stopLeavesRunning = true
        let failedStop = await VPNPowerController.stop()
        expect(failedStop == .failed(stopMessage),
               "stop timeout reports stop failure, got \(failedStop)")

        // Stop failure keeps the live isRunning true.
        let harness = ProxyStoreOutcomeHarness()
        harness.isRunning = false
        harness.applyLiveToggleOutcome(.failed(stopMessage))
        expect(harness.isRunning && harness.lastError == stopMessage,
               "applying stop failure keeps running state and error")
        harness.applyLiveToggleOutcome(.cancelled)
        expect(harness.isRunning,
               "cancelled outcome uses real tunnel running state")
        expect(harness.lastError == stopMessage,
               "cancelled outcome must not clear stop failure error")

        // Cancel-start with successful stop -> cancelled/stopped cleanly.
        manager.reset()
        manager.stopLeavesRunning = false
        manager.startGate.reset(open: false)
        let startA = Task { @MainActor in await VPNPowerController.toggle() }
        await waitUntil("first start in flight") { manager.startCalls == 1 }
        let cancelB = Task { @MainActor in await VPNPowerController.toggle() }
        let cancelOutcome = await cancelB.value
        expect(cancelOutcome == .cancelled,
               "successful cancel-start reports cancelled, got \(cancelOutcome)")
        manager.startGate.release()
        let startOutcome = await startA.value
        expect(startOutcome == .cancelled, "cancelled start reports cancelled: \(startOutcome)")
        expect(!manager.isRunning, "successful stop leaves tunnel stopped")

        // Order 1: stop timeout returns first, then the cancelled start returns.
        manager.reset()
        manager.stopLeavesRunning = true
        manager.startGate.reset(open: false)
        let start1 = Task { @MainActor in await VPNPowerController.toggle() }
        await waitUntil("start1 entered") { manager.startCalls == 1 }
        let stop1 = Task { @MainActor in await VPNPowerController.toggle() }
        let stopOutcome1 = await stop1.value
        expect(stopOutcome1 == .failed(stopMessage),
               "cancel-start stop timeout reports stop failure: \(stopOutcome1)")
        let state1 = ProxyStoreOutcomeHarness()
        state1.applyLiveToggleOutcome(stopOutcome1)
        manager.startGate.release()
        let startResult1 = await start1.value
        expect(startResult1 == .cancelled, "start1 returns cancelled")
        state1.applyLiveToggleOutcome(startResult1)
        expect(state1.isRunning, "order1: isRunning follows real tunnel status")
        expect(state1.lastError == stopMessage,
               "order1: late cancelled start must not clear stop failure")

        // After stop failure the master switch must still be able to stop.
        manager.stopLeavesRunning = false
        let retry1 = await VPNPowerController.toggle()
        expect(retry1 == .stopped,
               "after stop failure, tapping master switch stops again: \(retry1)")
        expect(manager.stopCalls == 2, "retry issued a second stop")

        // Order 2: cancelled start returns first, then stop timeout returns.
        manager.reset()
        manager.stopLeavesRunning = true
        manager.startGate.reset(open: false)
        manager.stopGate.reset(open: false)
        let start2 = Task { @MainActor in await VPNPowerController.toggle() }
        await waitUntil("start2 entered") { manager.startCalls == 1 }
        let stop2 = Task { @MainActor in await VPNPowerController.toggle() }
        await waitUntil("stop2 entered") { manager.stopCalls == 1 }
        manager.startGate.release()
        let startResult2 = await start2.value
        expect(startResult2 == .cancelled, "start2 returns cancelled while stop in flight")
        let state2 = ProxyStoreOutcomeHarness()
        state2.applyLiveToggleOutcome(startResult2)
        expect(state2.isRunning,
               "order2: cancelled start uses real tunnel state while stop in flight")
        expect(state2.lastError == nil, "order2: no error before stop result")
        manager.stopGate.release()
        let stopOutcome2 = await stop2.value
        expect(stopOutcome2 == .failed(stopMessage),
               "order2: stop timeout reports stop failure: \(stopOutcome2)")
        state2.applyLiveToggleOutcome(stopOutcome2)
        expect(state2.isRunning && state2.lastError == stopMessage,
               "order2: final state keeps running and stop failure")
        manager.stopLeavesRunning = false
        let retry2 = await VPNPowerController.toggle()
        expect(retry2 == .stopped,
               "order2: after stop failure master switch can stop: \(retry2)")

        print("PASS: stopfix zombie notice, error notice revision, live stop truth and both return orders")
    }

    @MainActor
    static func waitUntil(_ what: String, timeout: Int = 300, _ condition: () -> Bool) async {
        for _ in 0..<timeout {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        expect(condition(), "timed out waiting for \(what)")
    }
}
