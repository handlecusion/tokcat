import DataSource
import Foundation
import Testing

@testable import Model

// Antigravity quota is opt-in and is not part of the 30-minute provider
// fan-out. These tests pin the clock and the single-flight guard without
// spawning `agy`.

@MainActor
private final class FanOutProbe {
    private(set) var calls = 0

    func payload() async -> AgentUsagePayload {
        calls += 1
        return AgentUsagePayload(
            generatedAt: "2026-01-01T00:00:0\(min(calls, 9)).000Z", agents: [])
    }
}

@MainActor
private final class AntigravityProbe {
    private(set) var calls = 0
    var onCall: (() -> Void)?
    var snapshot = AgentUsageSnapshot(
        clientId: "antigravity", source: "cli", updatedAt: "2026-01-01T00:05:00.000Z",
        windows: [UsageWindow(label: "Gemini · 5h", usedPercent: 25, remainingPercent: 75)])

    func run() async -> AgentUsageSnapshot {
        calls += 1
        onCall?()
        return snapshot
    }
}

@MainActor
private func settle(
    until condition: () -> Bool, _ label: String,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    for _ in 0..<10_000 {
        if condition() { return }
        await Task.yield()
    }
    Issue.record("timed out waiting for \(label)", sourceLocation: sourceLocation)
}

@Suite @MainActor struct AntigravityQuotaRefreshTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func backgroundRefreshDoesNotRunAgyAndKeepsTheLastSnapshot() async {
        let providers = FanOutProbe()
        let agy = AntigravityProbe()
        let store = makeStore(providers: providers, agy: agy)
        store.setAntigravityQuotaEnabled(true)

        store.refresh()
        await settle(until: { !store.isRefreshing }, "background refresh")
        #expect(providers.calls == 1)
        #expect(agy.calls == 0)

        store.refreshAntigravityIfDue(now: t0)
        await settle(until: { !store.isAntigravityRefreshing }, "agy read")
        #expect(agy.calls == 1)
        #expect(store.payload?.agents.contains { $0.clientId == "antigravity" } == true)

        store.refresh()
        await settle(until: { !store.isRefreshing && providers.calls == 2 }, "second background refresh")
        #expect(agy.calls == 1)
        let kept = store.payload?.agents.first { $0.clientId == "antigravity" }
        #expect(kept?.windows.map(\.label) == ["Gemini · 5h"])
        #expect(kept?.windows.map(\.remainingPercent) == [75])
    }

    @Test func popoverAndRefreshNowShareTheFiveMinuteGap() async {
        let providers = FanOutProbe()
        let agy = AntigravityProbe()
        let store = makeStore(providers: providers, agy: agy)
        store.setAntigravityQuotaEnabled(true)

        store.refreshIfStale(now: t0)
        await settle(until: { !store.isRefreshing && !store.isAntigravityRefreshing }, "first popover")
        #expect(agy.calls == 1)
        let providersAfterOpen = providers.calls

        store.refreshIfStale(now: t0.addingTimeInterval(4 * 60))
        store.refreshNow(now: t0.addingTimeInterval(4 * 60))
        await settle(until: { !store.isRefreshing && !store.isAntigravityRefreshing }, "inside the gap")
        #expect(agy.calls == 1)
        #expect(providers.calls > providersAfterOpen)

        store.refreshNow(now: t0.addingTimeInterval(QuotaStore.antigravityMinimumInterval))
        await settle(until: { agy.calls == 2 && !store.isAntigravityRefreshing }, "after five minutes")
        #expect(agy.calls == 2)
    }

    @Test func aSecondRequestWhileAgyIsRunningIsDropped() async {
        let agy = AntigravityProbe()
        let store = makeStore(providers: FanOutProbe(), agy: agy)
        store.setAntigravityQuotaEnabled(true)
        agy.onCall = {
            store.refreshAntigravityIfDue(now: self.t0)
            store.refreshNow(now: self.t0)
        }

        store.refreshAntigravityIfDue(now: t0)
        await settle(until: { !store.isAntigravityRefreshing }, "single flight")
        #expect(agy.calls == 1)
    }

    @Test func optInOffNeverRunsAgyAndClearsAPreviousSnapshot() async {
        let agy = AntigravityProbe()
        let store = makeStore(providers: FanOutProbe(), agy: agy)
        store.setAntigravityQuotaEnabled(true)
        store.refreshAntigravityIfDue(now: t0)
        await settle(until: { !store.isAntigravityRefreshing }, "enabled read")
        #expect(agy.calls == 1)

        store.setAntigravityQuotaEnabled(false)
        #expect(store.payload?.agents.contains { $0.clientId == "antigravity" } == false)

        store.refreshIfStale(now: t0.addingTimeInterval(10 * 60))
        store.refreshNow(now: t0.addingTimeInterval(10 * 60))
        store.refreshAntigravityIfDue(now: t0.addingTimeInterval(10 * 60))
        await settle(until: { !store.isRefreshing }, "refreshes while disabled")
        #expect(agy.calls == 1)
        #expect(store.payload?.agents.contains { $0.clientId == "antigravity" } == false)
    }

    private func makeStore(providers: FanOutProbe, agy: AntigravityProbe) -> QuotaStore {
        let store = QuotaStore()
        store.runProviders = { await providers.payload() }
        store.runAntigravity = { await agy.run() }
        return store
    }
}
