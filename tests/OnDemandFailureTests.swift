import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
struct OnDemandFailureTests {
    @MainActor
    static func main() async {
        TunnelManager.shared.isRunning = true
        TunnelManager.shared.failNext = true
        let store = OnDemandStore()
        store.enabled = true
        store.excludedSSIDs = ["Home"]
        store.directSSIDs = ["Home"]

        let first = await store.installRulesIfNeeded()
        expect(!first, "failed manager save returns false")
        expect(TunnelManager.shared.updateCalls == 1,
               "first install attempted the manager save")
        expect(store.applyMessage?.contains("按需规则保存失败") == true,
               "failure is reported to the user: \(store.applyMessage ?? "nil")")

        TunnelManager.shared.failNext = false
        let second = await store.installRulesIfNeeded()
        expect(second, "retry after failed save succeeds")
        expect(TunnelManager.shared.updateCalls == 2,
               "failed save did not mark rules installed; retry attempted again")
        print("PASS: on-demand failed save leaves rules pending for retry")
    }
}
