import DataSource
import Foundation

// Port of agent_usage::run() (:293-312).
//
// Each provider is gated by its own isConfigured check: unconfigured agents
// are omitted from the payload entirely (no tile), while configured-but-
// broken ones surface an error snapshot. The first four preserve their
// legacy order, with native-only providers appended.
//
// Antigravity is not in this fan-out. `agy usage` contacts Google, and
// Google has suspended accounts for third-party tools that poll it. That
// read is opt-in and runs from QuotaStore only when the limits view is
// shown or the user chooses Refresh Now.
//
// The providers run concurrently. Each snapshot is independent and the
// order is reassembled below.
public enum AgentQuota {
    public static func run() async -> AgentUsagePayload {
        let generatedAt = QuotaDates.rfc3339Millis(Date())

        async let codex: AgentUsageSnapshot? = CodexQuotaProvider.isConfigured
            ? CodexQuotaProvider.fetch() : nil
        async let claude: AgentUsageSnapshot? = ClaudeQuotaProvider.isConfigured
            ? ClaudeQuotaProvider.fetch() : nil
        async let grok: AgentUsageSnapshot? = GrokQuotaProvider.isConfigured
            ? GrokQuotaProvider.fetch() : nil
        async let cursor: AgentUsageSnapshot? = CursorQuotaProvider.isConfigured
            ? CursorQuotaProvider.fetch() : nil

        let agents = await [codex, claude, grok, cursor].compactMap { $0 }
        return AgentUsagePayload(generatedAt: generatedAt, agents: agents)
    }
}
