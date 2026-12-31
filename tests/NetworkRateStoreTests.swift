import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct NetworkRateStoreTests {
    @MainActor
    static func main() async {
        let store = NetworkRateStore.shared
        let sample = NetworkAttribution.ConnectionSample.init(id:up:down:kind:)
        store.isActive = true
        store.reset()

        // First sample is a baseline: zero rates.
        store.consume([sample(1, 100, 1000, .network(.proxy))], at: Date(timeIntervalSince1970: 100))
        expect(store.rate(for: .proxy) == NetworkAttribution.Rate(), "first sample is zero")

        // Second sample computes per-network bytes/s from dt.
        store.consume([
            sample(1, 300, 3000, .network(.proxy)),
            sample(2, 0, 400, .network(.tailscale)),
        ], at: Date(timeIntervalSince1970: 102))
        expect(store.rate(for: .proxy) == NetworkAttribution.Rate(up: 100, down: 1000), "proxy rate from snapshot delta")
        expect(store.rate(for: .network(.tailscale)) == NetworkAttribution.Rate(up: 0, down: 200), "tailscale rate")
        expect(store.rate(for: .network(.wireguard)) == NetworkAttribution.Rate(), "wireguard idle zero")

        // Inactive stops publishing and resets baseline.
        store.isActive = false
        expect(store.rates.values.allSatisfy { $0 == NetworkAttribution.Rate() }, "deactivation resets rates")
        store.isActive = true
        store.consume([sample(1, 900, 9000, .network(.proxy))], at: Date(timeIntervalSince1970: 200))
        expect(store.rate(for: .proxy) == NetworkAttribution.Rate(), "reactivation first sample is new baseline")
        store.consume([sample(1, 1000, 9500, .network(.proxy))], at: Date(timeIntervalSince1970: 201))
        expect(store.rate(for: .proxy) == NetworkAttribution.Rate(up: 100, down: 500), "rates continue after reactivation")

        // Inactive consume is ignored entirely (no rates changed).
        store.isActive = false
        store.consume([sample(1, 5000, 50000, .network(.proxy))], at: Date(timeIntervalSince1970: 300))
        expect(store.rate(for: .proxy) == NetworkAttribution.Rate(), "inactive consume ignored")

        print("PASS: network rate store baseline, deltas, deactivation reset and inactive gating")
    }
}
