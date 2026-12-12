import DataSource
import Foundation
import Testing

@testable import Model

@Suite struct AntigravityPlanTests {
    @Test func canPinAModelGroupOrAutomaticallyWarnOnTheTightestLimit() throws {
        let provider = try JSONDecoder().decode(PlanProvider.self, from: Data("\"antigravity\"".utf8))
        #expect(provider == .antigravity)
        #expect(quotaTileProviders.contains(provider.rawValue))
        let windows = [
            UsageWindow(label: "Gemini · 5h", usedPercent: 31, remainingPercent: 69),
            UsageWindow(label: "Claude & GPT · Weekly", usedPercent: 91, remainingPercent: 9),
        ]
        let payload = AgentUsagePayload(generatedAt: "", agents: [
            AgentUsageSnapshot(clientId: provider.rawValue, source: "cli", updatedAt: "", windows: windows)
        ])
        let pinned = PlanSelection(provider: provider, window: windows[0].label, displayMode: .left)
        #expect(PlanLogic.computeTrayTitle(mode: .planPercent, stats: nil,
                                           agentUsage: payload, plan: pinned) == "Antigravity 69% left")
        #expect(PlanLogic.computeTrayTitle(mode: .planPercent, stats: nil,
                                           agentUsage: payload) == "⚠ Antigravity 91%")
    }

    @Test func keepsQuotaAndPlanSelectionWhileStaleThenReplacesItOnRecovery() {
        let firstStamp = "2026-12-12T00:00:00.000Z"
        let retryStamp = "2026-12-12T00:30:00.000Z"
        let first = AgentUsageSnapshot(
            clientId: "antigravity", source: "cli", updatedAt: firstStamp,
            windows: [UsageWindow(label: "Gemini · 5h", usedPercent: 35, remainingPercent: 65)])
        let previous = AgentUsagePayload(generatedAt: firstStamp, agents: [first])
        let failed = AgentUsageSnapshot(
            clientId: "antigravity", source: "cli", updatedAt: retryStamp, error: "quota command failed")
        let now = Date(timeIntervalSince1970: 1_797_035_400)
        let stale = QuotaStore.carryingLastGood(
            AgentUsagePayload(generatedAt: retryStamp, agents: [failed]), over: previous, now: now)
        #expect(stale.agents[0].stale == true)
        #expect(stale.agents[0].updatedAt == firstStamp)
        #expect(stale.agents[0].windows == first.windows)
        #expect(stale.agents[0].error == "quota command failed")
        let plan = PlanSelection(provider: .antigravity, window: "Gemini · 5h", displayMode: .left)
        #expect(PlanLogic.computeTrayTitle(mode: .planPercent, stats: nil,
                                          agentUsage: stale, plan: plan) == "Antigravity 65% left")

        let fresh = AgentUsageSnapshot(
            clientId: "antigravity", source: "language-server", updatedAt: retryStamp,
            windows: [UsageWindow(label: "Gemini · 5h", usedPercent: 60, remainingPercent: 40)])
        let recovered = QuotaStore.carryingLastGood(
            AgentUsagePayload(generatedAt: retryStamp, agents: [fresh]), over: stale, now: now)
        #expect(recovered.agents[0] == fresh)
        #expect(recovered.agents[0].stale == nil)
        #expect(recovered.agents[0].error == nil)
    }

    @Test func combinesLiveRowsUnderTheDashboardClient() {
        let rows = ["gemini-4-neon", "claude-sonnet-4-6"].map {
            TraceRow(client: "antigravity", agent: "main", model: $0,
                     tokens: 150, messages: 1, tokensPerMin: 15)
        }
        #expect(TraceClients.liveClientIds(rows) == ["antigravity"])
        let combined = TraceCollapse.collapseByClient(rows)
        #expect(combined.count == 1)
        #expect(combined.first?.tokensPerMin == 30)
    }
}
