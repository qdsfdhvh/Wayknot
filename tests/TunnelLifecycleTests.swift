import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct TunnelLifecycleTests {
    static func main() async {
        // A1: internal reconnect disconnect is not an unexpected drop.
        var lc = TunnelLifecycle()
        lc.stopForReconnect(willRestart: true)
        expect(lc.disconnected() == .ignore, "reconnect stop must not look like unexpected disconnect")
        expect(lc.isUserInitiatedStop == false, "reconnect stop does not set user stop flag")
        expect(lc.startRequested(manual: false, expectedGeneration: 0), "restart allowed when no user stop")
        expect(lc.disconnected() == .unexpected, "a real drop after reconnect still counts as unexpected")

        // Last network off: normal close, no unexpected banner.
        var off = TunnelLifecycle()
        off.stopForReconnect(willRestart: false)
        expect(off.disconnected() == .ignore, "last-network-off close is not unexpected")
        expect(off.isUserInitiatedStop, "last-network-off close is recorded as normal close")

        // A2: stale user-stop flag is cleared by an external connect.
        var stale = TunnelLifecycle()
        stale.userStop(statusIsActive: false)
        expect(stale.isUserInitiatedStop, "user stop sets flag")
        stale.connected()
        expect(!stale.isUserInitiatedStop, "external connect clears stale stop flag")
        expect(stale.canAutoStart(expectedGeneration: 0) == false, "old generation blocked")

        // A stop tapped while still connected must not be cleared by a stale connected event.
        var active = TunnelLifecycle()
        active.connected()
        let gen = active.userStopGeneration
        active.userStop(statusIsActive: true)
        active.connected()
        expect(active.isUserInitiatedStop, "connected before disconnect must not clear fresh user stop")
        expect(active.disconnected() == .ignore, "user stop disconnect is normal")
        expect(!active.canAutoStart(expectedGeneration: gen), "old generation cannot auto-start")
        active.connected()
        expect(!active.isUserInitiatedStop, "later real external connect clears flag")

        // User stop between internal stop and start wins via generation.
        var win = TunnelLifecycle()
        win.stopForReconnect(willRestart: true)
        let before = win.userStopGeneration
        win.userStop(statusIsActive: true)
        expect(!win.startRequested(manual: false, expectedGeneration: before), "user stop wins over auto restart")

        // A reconnect stop that times out while still connected must not
        // leave reconnecting stuck forever and swallow the next real drop.
        var timedOut = TunnelLifecycle()
        timedOut.stopForReconnect(willRestart: true)
        timedOut.reconnectStopTimedOut()
        expect(timedOut.disconnected() == .unexpected,
               "timed-out reconnect stop clears reconnecting for later unexpected drop")
        expect(!timedOut.isUserInitiatedStop, "timeout itself is not a user stop")

        // Item 2: user stop landing during async arm (before startVPNTunnel)
        // cancels the start and never issues startVPNTunnel.
        do {
            var generation = 7
            var startIssued = 0
            do {
                do {
                    try await TunnelStartArmGate.armAndStart(
                        expectedGeneration: generation,
                        currentGeneration: { generation },
                        arm: { generation += 1 },
                        issueStart: { startIssued += 1 })
                    expect(false, "generation change during arm must cancel start")
                } catch is TunnelStartArmGate.Cancelled {
                    // expected
                } catch {
                    expect(false, "unexpected error: \(error)")
                }
                expect(startIssued == 0, "startVPNTunnel must not run after user stop during arm")
                do {
                    try await TunnelStartArmGate.armAndStart(
                        expectedGeneration: generation,
                        currentGeneration: { generation },
                        arm: { generation += 0 },
                        issueStart: { startIssued += 1 })
                } catch {
                    expect(false, "unchanged generation must issue start without error")
                }
                expect(startIssued == 1, "unchanged generation issues start once")
            }
        }

        // Item 1: confirmTunnelUp treats a disconnect after a user stop as
        // cancellation, not a failed start.
        do {
            expect(TunnelConfirmGate.decide(
                status: .disconnected, sawConnecting: true,
                unexpectedDisconnect: false, generationMatches: false) == .cancelled,
                "user stop during confirm is cancellation")
            expect(TunnelConfirmGate.decide(
                status: .disconnected, sawConnecting: true,
                unexpectedDisconnect: false, generationMatches: true) == .failed,
                "real start failure still reports failed")
            expect(TunnelConfirmGate.decide(
                status: .connected, sawConnecting: true,
                unexpectedDisconnect: false, generationMatches: false) == .cancelled,
                "cancelled start never reports connected")
            expect(TunnelConfirmGate.decide(
                status: .connecting, sawConnecting: true,
                unexpectedDisconnect: false, generationMatches: true) == .wait,
                "normal connecting keeps waiting")
        }

        // Item 4: second toggle while starting cancels via stop; taps while
        // stopping are ignored; regular stop ignores repeats too.
        do {
            var gate = VPNPowerGate()
            expect(gate.requestToggle(isRunning: false, isTransitioning: false) == .start,
                   "idle toggle starts")
            expect(gate.requestToggle(isRunning: false, isTransitioning: false) == .cancelStart,
                   "second toggle during start cancels")
            expect(gate.requestToggle(isRunning: false, isTransitioning: false) == .ignore,
                   "repeat tap while cancelling/stopping is ignored")
            gate.finishStart()
            expect(gate.requestToggle(isRunning: false, isTransitioning: false) == .ignore,
                   "tap while stop still in progress is ignored")
            gate.finishStop()
            expect(gate.requestToggle(isRunning: false, isTransitioning: false) == .start,
                   "after stop completes a new toggle starts")
            gate.finishStart()
            expect(gate.requestToggle(isRunning: true, isTransitioning: false) == .stop,
                   "toggle while running stops")
            expect(gate.requestToggle(isRunning: true, isTransitioning: false) == .ignore,
                   "repeat toggle while stopping is ignored")
            gate.finishStop()
            expect(gate.requestStart(isRunning: false, isTransitioning: false) == .start,
                   "start request can begin after stop")
        }

        // Issue 5: every await after confirm is generation-guarded; a user
        // stop during rule installation withdraws installed rules.
        do {
            var gen = 3
            var events: [String] = []
            let proceed = await TunnelOnDemandArmGate.armAfterConfirm(
                expectedGeneration: 3,
                currentGeneration: { gen },
                syncFromManager: { events.append("sync") },
                installRules: { events.append("install"); return true },
                suspendRules: { events.append("suspend") })
            expect(proceed == .proceed && events == ["sync", "install"],
                   "normal post-confirm arm syncs then installs: \(proceed) \(events)")

            // User stop during sync: never install.
            gen = 4; events = []
            let cancelledInSync = await TunnelOnDemandArmGate.armAfterConfirm(
                expectedGeneration: 4,
                currentGeneration: { gen },
                syncFromManager: { gen = 5; events.append("sync") },
                installRules: { events.append("install"); return true },
                suspendRules: { events.append("suspend") })
            expect(cancelledInSync == .cancelled && events == ["sync"],
                   "user stop during sync aborts before install: \(cancelledInSync) \(events)")

            // User stop during install: the just-installed rules are withdrawn.
            gen = 6; events = []
            let cancelledInInstall = await TunnelOnDemandArmGate.armAfterConfirm(
                expectedGeneration: 6,
                currentGeneration: { gen },
                syncFromManager: { events.append("sync") },
                installRules: { gen = 7; events.append("install"); return true },
                suspendRules: { events.append("suspend") })
            expect(cancelledInInstall == .cancelled && events == ["sync", "install", "suspend"],
                   "user stop during install withdraws rules: \(cancelledInInstall) \(events)")

            // Stop already recorded before sync: do not even sync or install.
            gen = 9; events = []
            let cancelledBeforeSync = await TunnelOnDemandArmGate.armAfterConfirm(
                expectedGeneration: 8,
                currentGeneration: { gen },
                syncFromManager: { events.append("sync") },
                installRules: { events.append("install"); return true },
                suspendRules: { events.append("suspend") })
            expect(cancelledBeforeSync == .cancelled && events.isEmpty,
                   "stale generation skips sync and install: \(cancelledBeforeSync) \(events)")
        }

        // A6: cancelled waiter returns promptly instead of spinning for 5 s.
        let start = Date()
        let task = Task {
            await TunnelStopWaiter.waitUntilDisconnected(timeout: 5, isDisconnected: { false })
        }
        task.cancel()
        await task.value
        let elapsed = Date().timeIntervalSince(start)
        expect(elapsed < 0.5, "cancelled stop waiter must return promptly, took \(elapsed)s")

        print("PASS: tunnel lifecycle reconnect/drop/stale-stop/user-stop-wins, arm/confirm gates, VPNPowerGate cancel semantics and cancellation waiter")
    }
}
