import Foundation

@main
struct HomeStateTests {
    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    static func input(
        hasNetworks: Bool = true,
        observed: HomeObservedStatus = .disconnected,
        observedChangedAt: Date? = nil,
        ignoredObserved: HomeObservedStatus? = nil,
        intent: HomePowerIntent? = nil,
        startError: String? = nil,
        localFailure: String? = nil,
        isApplying: Bool = false,
        now: Date? = nil
    ) -> HomeHubInput {
        HomeHubInput(
            hasNetworks: hasNetworks,
            observed: observed,
            observedChangedAt: observedChangedAt ?? t0,
            ignoredObserved: ignoredObserved,
            intent: intent,
            startError: startError,
            localFailure: localFailure,
            isApplying: isApplying,
            now: now ?? t0,
            startTimeout: HomeHubEvaluator.startTimeout,
            stopTimeout: HomeHubEvaluator.stopTimeout)
    }

    static func check(_ condition: Bool, _ message: String) {
        precondition(condition, message)
    }

    static func main() {
        // 1. First use: no power, no rails, no spinner.
        var e = HomeHubEvaluator.evaluate(input(hasNetworks: false))
        check(e.phase == .firstUse, "first use phase")
        check(!e.powerEnabled && !e.powerOn && !e.showsSpinner, "first use power state")
        check(e.rails == .none && e.timeoutDeadline == nil, "first use rails/deadline")

        // 2. Disconnected: off, enabled, gray rails.
        e = HomeHubEvaluator.evaluate(input())
        check(e.phase == .disconnected, "disconnected phase")
        check(!e.powerOn && !e.showsSpinner && e.powerEnabled, "disconnected power")
        check(e.rails == .inactive, "disconnected rails")

        // 3. Connected: on, enabled, colored live rails, no timer deadline.
        e = HomeHubEvaluator.evaluate(input(observed: .connected))
        check(e.phase == .connected, "connected phase")
        check(e.powerOn && !e.showsSpinner && e.powerEnabled, "connected power")
        check(e.rails == .live && e.timeoutDeadline == nil, "connected rails/deadline")

        // 4. Press start while NEVPNStatus is still disconnected: immediate connecting.
        e = HomeHubEvaluator.evaluate(input(intent: .starting(t0), now: t0))
        check(e.phase == .connecting, "immediate connecting phase")
        check(!e.powerOn && e.showsSpinner && !e.powerEnabled, "immediate connecting power")
        check(e.rails == .inactive && !e.clearIntent, "immediate connecting rails")
        check(e.timeoutDeadline == t0.addingTimeInterval(HomeHubEvaluator.startTimeout),
              "connecting deadline")

        // 5. Connected while start intent pending clears intent.
        e = HomeHubEvaluator.evaluate(input(observed: .connected, intent: .starting(t0)))
        check(e.phase == .connected && e.clearIntent && e.rails == .live, "start->connected")

        // 6. Start confirmation timeout (intent pending too long) -> failed, no spinner.
        let late = t0.addingTimeInterval(HomeHubEvaluator.startTimeout + 1)
        e = HomeHubEvaluator.evaluate(input(observed: .connecting, observedChangedAt: t0,
                                            intent: .starting(t0), now: late))
        check(e.phase == .failed(.startTimeout), "start intent timeout phase")
        check(!e.powerOn && !e.showsSpinner && e.powerEnabled && e.clearIntent,
              "start intent timeout power")
        check(e.rails == .inactive && e.timeoutDeadline == nil, "start intent timeout rails")

        // 7. Observed connecting stuck without intent -> timeout failure.
        e = HomeHubEvaluator.evaluate(input(observed: .connecting, observedChangedAt: t0, now: late))
        check(e.phase == .failed(.startTimeout), "observed connecting timeout")
        check(!e.showsSpinner && e.powerEnabled, "observed connecting timeout spinner off")

        // 8. Stop pressed while connected: immediate disconnecting spinner/gray.
        e = HomeHubEvaluator.evaluate(input(observed: .connected, intent: .stopping(t0), now: t0))
        check(e.phase == .disconnecting, "immediate disconnecting phase")
        check(e.showsSpinner && !e.powerEnabled && e.rails == .inactive, "immediate disconnecting state")
        check(e.timeoutDeadline == t0.addingTimeInterval(HomeHubEvaluator.stopTimeout), "stop deadline")

        // 9. Stop intent resolves on disconnected.
        e = HomeHubEvaluator.evaluate(input(observed: .disconnected, intent: .stopping(t0)))
        check(e.phase == .disconnected && e.clearIntent, "stop->disconnected")
        check(!e.showsSpinner && e.powerEnabled, "stop->disconnected state")

        // 10. Stop timeout while still connected -> back to connected (stop failed).
        let stopLate = t0.addingTimeInterval(HomeHubEvaluator.stopTimeout + 1)
        e = HomeHubEvaluator.evaluate(input(observed: .connected, intent: .stopping(t0), now: stopLate))
        check(e.phase == .connected && e.clearIntent && e.powerOn, "stop timeout fallback connected")

        // 11. Stop timeout while disconnecting -> treat as disconnected, no spinner.
        e = HomeHubEvaluator.evaluate(input(observed: .disconnecting, observedChangedAt: t0,
                                            intent: .stopping(t0), now: stopLate))
        check(e.phase == .disconnected && e.clearIntent && !e.showsSpinner, "stop timeout fallback disconnected")

        // 12. Observed disconnecting stuck without intent -> timeout to disconnected.
        e = HomeHubEvaluator.evaluate(input(observed: .disconnecting, observedChangedAt: t0, now: stopLate))
        check(e.phase == .disconnected && !e.showsSpinner && e.clearIntent, "observed disconnect timeout")

        // 13. Reasserting shows reconnecting; timeout -> failed(.reconnectTimeout).
        e = HomeHubEvaluator.evaluate(input(observed: .reasserting, observedChangedAt: t0, now: t0))
        check(e.phase == .reconnecting && e.showsSpinner && !e.powerEnabled, "reasserting phase")
        check(e.rails == .inactive, "reasserting rails")
        e = HomeHubEvaluator.evaluate(input(observed: .reasserting, observedChangedAt: t0, now: late))
        check(e.phase == .failed(.reconnectTimeout), "reasserting timeout")

        // 14. Start error while disconnected -> failed(error), power off usable, gray rails.
        e = HomeHubEvaluator.evaluate(input(observed: .disconnected, startError: "boom"))
        check(e.phase == .failed(.error("boom")), "start error phase")
        check(!e.powerOn && !e.showsSpinner && e.powerEnabled && e.rails == .inactive, "start error state")

        // 15. Local timeout failure overrides stuck connecting (no infinite spinner).
        e = HomeHubEvaluator.evaluate(input(observed: .connecting, localFailure: "超时"))
        check(e.phase == .failed(.other("超时")) && !e.showsSpinner, "local failure overrides")

        // 16. Ignored connecting (after timeout) behaves as disconnected.
        e = HomeHubEvaluator.evaluate(input(observed: .connecting, ignoredObserved: .connecting,
                                            localFailure: "超时", now: t0))
        check(e.phase == .failed(.other("超时")), "ignored connecting with local failure")
        e = HomeHubEvaluator.evaluate(input(observed: .connecting, ignoredObserved: .connecting, now: t0))
        check(e.phase == .disconnected, "ignored connecting without failure")

        // 17. Ignored disconnecting (stop timeout) behaves as disconnected.
        e = HomeHubEvaluator.evaluate(input(observed: .disconnecting, ignoredObserved: .disconnecting))
        check(e.phase == .disconnected && !e.showsSpinner, "ignored disconnecting")

        // 18. Applying: connected keeps live rails/on power but disabled; disconnected gray/off.
        e = HomeHubEvaluator.evaluate(input(observed: .connected, isApplying: true))
        check(e.phase == .applying && e.powerOn && e.rails == .live && !e.powerEnabled, "applying connected")
        e = HomeHubEvaluator.evaluate(input(observed: .disconnected, isApplying: true))
        check(e.phase == .applying && !e.powerOn && e.rails == .inactive && !e.powerEnabled, "applying disconnected")

        // 19. Background -> foreground jump: elapsed time resolves pending start timeout.
        e = HomeHubEvaluator.evaluate(input(ignoredObserved: nil, intent: .starting(t0), now: late))
        check(e.phase == .failed(.startTimeout) && e.clearIntent, "background time jump start timeout")

        // 20. Connected while stop pending clears intent back to connected (no spinner).
        e = HomeHubEvaluator.evaluate(input(observed: .connected, intent: .stopping(t0), now: t0))
        check(e.phase == .disconnecting, "stop pending spinner before timeout")
        e = HomeHubEvaluator.evaluate(input(observed: .connected, intent: .stopping(t0),
                                            now: t0.addingTimeInterval(2)))
        check(e.phase == .disconnecting && e.timeoutDeadline == t0.addingTimeInterval(HomeHubEvaluator.stopTimeout),
              "stop pending deadline stays fixed")

        print("PASS: home hub state transitions, immediate connecting, timeouts, reasserting and recovery")
    }
}
