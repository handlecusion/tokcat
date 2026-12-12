import DataSource
import Testing

@testable import Collector

@Suite struct AntigravityPricingTests {
    @Test func pricesIncludeCachedInputAndThinkingAtTheModelRate() {
        let tokens = TokenBreakdown(input: 1_000, output: 150, cacheRead: 500,
                                    cacheWrite: 0, reasoning: 50)
        func message(_ model: String, _ timestamp: Int64) -> UsageMessage {
            UsageMessage(client: "antigravity", modelId: model, providerId: "google",
                         timestampMs: timestamp, tokens: tokens, cost: 0)
        }
        let jan2027: Int64 = 1_798_761_600_000
        let priced = UsageGraph.priceMessages([
            message("gemini-4-neon", jan2027),
            message("gemini-4-carbon", jan2027),
            message("gemini-4-hydrogen", jan2027),
            message("gemini-3.6-flash", jan2027 - 1),
            message("gemini-3.6-flash", jan2027),
        ])
        #expect(priced.count == 5)
        for (row, expected) in zip(priced, [0.006075, 0.0081, 0.0030375, 0.0015375, 0.003075]) {
            #expect(abs(row.cost - expected) < 1e-10)
        }
    }
}
