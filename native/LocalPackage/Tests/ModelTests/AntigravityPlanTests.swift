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
