import Collector
import Combine
import DataSource
import Foundation

// OAuth quota store — the native home of what the Tauri app split between
// spawn_refresh_loop (30-minute agent-usage emits), useAgentUsage.ts (the
// popover staleness top-up), and the set_cursor_usage_enabled command.
//
// Owns the AgentUsagePayload the AgentLimitsCard, SettingsSheet plan radios
// and the plan_percent tray title all read. macOS 13 target —
// ObservableObject + @Published, no @Observable.
@MainActor
public final class QuotaStore: ObservableObject {
    /// How stale the snapshot may be when the popover opens before we
    /// re-fetch. Mirrors POPOVER_MAX_AGE_MS in useAgentUsage.ts: five
    /// minutes, because a full refresh is four upstream calls plus three
    /// subprocess spawns, and the 30-minute cadence must keep meaning
    /// something during an active session.
    public static let staleAfterSeconds: TimeInterval = 5 * 60
    /// REFRESH_SECS — the backend refresh cadence. Antigravity is not on
    /// this loop: `agy usage` contacts Google, so it is opt-in and only
    /// runs from the popover and Refresh Now.
    private static let autoRefreshInterval: TimeInterval = 30 * 60
    /// Minimum gap between Antigravity CLI reads. Not shorter than the
    /// popover staleness window, and never the 30-minute background poll.
    public static let antigravityMinimumInterval: TimeInterval = 5 * 60
    /// How long a failing provider may keep showing its last good reading
    /// before the tile drops back to the bare error. A day out, every window
    /// a provider reports (five-hourly, weekly, monthly) has either rolled
    /// over or moved enough that the old numbers would mislead.
    nonisolated public static let staleCarrySeconds: TimeInterval = 24 * 60 * 60

    // MARK: - Published state

    /// The latest OAuth quota payload; nil until the first fetch lands.
    @Published public private(set) var payload: AgentUsagePayload?
    /// Wall-clock time of the newest payload (parsed from its own
    /// `generatedAt`, so machine sleep counts toward staleness).
    @Published public private(set) var fetchedAt: Date?
    /// True while a full provider fan-out is in flight. Also the re-entry
    /// guard: a refresh can outlive the staleness window when an upstream
    /// is timing out, and opening the popover then must not stack fetches.
    @Published public private(set) var isRefreshing = false
    /// Last Cursor usage-fetch failure (the settings toggle surfaces it and
    /// reverts, mirroring the App.tsx auto-revert effect).
    @Published public private(set) var cursorUsageError: String?

    private var autoRefreshTask: Task<Void, Never>?
    /// Set when the user asks for a refresh while one is already running.
    /// Drained by `refresh()` rather than starting a second concurrent pass,
    /// so repeated presses collapse into a single extra fetch.
    var pendingUserRefresh = false
    /// Opt-in for `agy usage`. Default off. The 30-minute loop never reads
    /// this; only the popover and Refresh Now do, and only while it is on.
    private(set) var antigravityQuotaEnabled = false
    /// Wall clock of the last Antigravity attempt that was actually started.
    /// Failures count, so a signed-out CLI is not retried on every popover
    /// open inside the minimum interval.
    private var antigravityFetchedAt: Date?
    /// Single-flight guard. A second request while `agy` is running is
    /// dropped, not queued: the minimum interval already covers a follow-up.
    private var antigravityTask: Task<Void, Never>?
    private(set) var isAntigravityRefreshing = false

    /// The provider fan-out, injectable so the refresh state machine can be
    /// tested without upstream calls. Production never replaces it; it
    /// is not public, so nothing outside this module can.
    /// Antigravity is not part of this closure.
    var runProviders: @Sendable () async -> AgentUsagePayload = {
        await AgentQuota.run()
    }
    /// One Antigravity CLI read. Replaced in tests so they never spawn `agy`.
    var runAntigravity: @Sendable () async -> AgentUsageSnapshot = {
        await AntigravityQuotaProvider.fetch()
    }

    public init() {}

    /// Providers that currently have quota windows, keyed by clientId —
    /// what the plan-source radios key their enabled/disabled state off.
    public var planSnapshots: [String: AgentUsageSnapshot] {
        var map: [String: AgentUsageSnapshot] = [:]
        for agent in payload?.agents ?? [] where !agent.windows.isEmpty {
            map[agent.clientId] = agent
        }
        return map
    }

    // MARK: - Lifecycle

    /// Kick the initial fetch and the 30-minute loop. Separate from init so
    /// tests can construct the store inertly.
    public func start() {
        refresh()
        guard autoRefreshTask == nil else { return }
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: UInt64(Self.autoRefreshInterval * 1_000_000_000))
                if Task.isCancelled { break }
                self?.refresh()
            }
        }
    }

    // MARK: - Refresh

    /// Run the four providers concurrently off-main and publish the result.
    ///
    /// Best-effort: a call while a fetch is in flight is dropped, which is
    /// what the automatic callers want. Use `refreshNow()` for a press the
    /// user is waiting on.
    public func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        let run = runProviders
        Task { [weak self] in
            while true {
                let payload = await Task.detached(priority: .utility) {
                    await run()
                }.value
                guard let self else { return }
                self.apply(payload)
                // A press that landed mid-fetch was answered with a payload
                // gathered before it, so run once more rather than reporting
                // the stale result as the response to it. isRefreshing stays
                // true across the hand-off, so the spinner does not blink.
                if self.pendingUserRefresh {
                    self.pendingUserRefresh = false
                    continue
                }
                self.isRefreshing = false
                return
            }
        }
    }

    /// Refresh on explicit user action — the header button, the Refresh Now
    /// menu item, and ⌘R.
    ///
    /// Never dropped, unlike `refresh()`. An in-flight fetch may have read
    /// its credentials before the user fixed them (running `claude` after an
    /// expired-token error is exactly this case), so answering the press with
    /// that fetch's result would strand the error on screen until the next
    /// 30-minute tick.
    ///
    /// Antigravity is the exception: Refresh Now still will not start `agy`
    /// again inside `antigravityMinimumInterval`.
    public func refreshNow(now: Date = Date()) {
        guard isRefreshing else {
            refresh()
            refreshAntigravityIfDue(now: now)
            return
        }
        pendingUserRefresh = true
        refreshAntigravityIfDue(now: now)
    }

    /// Popover-open top-up: only re-fetch when the snapshot is older than
    /// the staleness window (age measured against the payload's own
    /// generatedAt, so a lid-close counts rather than being skipped).
    /// Antigravity uses its own clock and is skipped entirely when the
    /// opt-in is off.
    public func refreshIfStale(now: Date = Date()) {
        if let fetchedAt {
            if now.timeIntervalSince(fetchedAt) >= Self.staleAfterSeconds {
                refresh()
            }
        } else {
            refresh()
        }
        refreshAntigravityIfDue(now: now)
    }

    /// Record the Settings opt-in. Turning it off drops any Antigravity
    /// quota snapshot immediately so the limits card and the menu-bar plan
    /// stop showing numbers from a check the user just disabled. Local
    /// token history is untouched. Turning it on does not itself spawn
    /// `agy`; the popover and Refresh Now do that.
    public func setAntigravityQuotaEnabled(_ enabled: Bool) {
        let turnedOff = antigravityQuotaEnabled && !enabled
        antigravityQuotaEnabled = enabled
        guard turnedOff, var payload else { return }
        payload.agents.removeAll { $0.clientId == "antigravity" }
        self.payload = payload
    }

    /// Start one `agy usage` read when the opt-in is on, none is in flight,
    /// and the last attempt is at least `antigravityMinimumInterval` old.
    public func refreshAntigravityIfDue(now: Date = Date()) {
        guard antigravityQuotaEnabled, antigravityTask == nil else { return }
        if let antigravityFetchedAt,
           now.timeIntervalSince(antigravityFetchedAt) < Self.antigravityMinimumInterval {
            return
        }
        antigravityFetchedAt = now
        isAntigravityRefreshing = true
        let run = runAntigravity
        antigravityTask = Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                await run()
            }.value
            guard let self else { return }
            defer {
                self.antigravityTask = nil
                self.isAntigravityRefreshing = false
            }
            // Disabled while the CLI was running: drop the result rather
            // than publishing a check the user turned off.
            guard self.antigravityQuotaEnabled else { return }
            self.mergeAntigravity(snapshot)
        }
    }

    private func apply(_ payload: AgentUsagePayload) {
        // A slow fetch must not walk the clock backwards past a newer one
        // (mirrors the generatedAtRef guard in useAgentUsage.ts).
        let stamp = Self.parseGeneratedAt(payload.generatedAt)
        if let stamp, let fetchedAt, stamp < fetchedAt { return }
        let now = stamp ?? Date()
        var merged = Self.carryingLastGood(payload, over: self.payload, now: now)
        // The 30-minute fan-out does not include Antigravity. Keep the last
        // CLI snapshot across those refreshes instead of wiping the tile.
        merged = Self.keepingAntigravityIfOmitted(merged, previous: self.payload)
        self.payload = merged
        self.fetchedAt = now
    }

    private func mergeAntigravity(_ snapshot: AgentUsageSnapshot) {
        let previous = payload
        var agents = previous?.agents.filter { $0.clientId != "antigravity" } ?? []
        agents.append(snapshot)
        let incoming = AgentUsagePayload(generatedAt: snapshot.updatedAt, agents: agents)
        let now = Self.parseGeneratedAt(snapshot.updatedAt) ?? Date()
        // A failed read keeps the last good windows (same carry as the
        // other providers) without moving the fan-out's staleness clock,
        // so opening the popover still refreshes Codex and Claude on time.
        self.payload = Self.carryingLastGood(incoming, over: previous, now: now)
    }

    /// The background payload has no Antigravity agent on purpose. Putting
    /// the previous one back is what makes "not in this refresh" different
    /// from "the provider failed and reported an empty snapshot".
    nonisolated static func keepingAntigravityIfOmitted(
        _ payload: AgentUsagePayload, previous: AgentUsagePayload?
    ) -> AgentUsagePayload {
        guard let previous,
              !payload.agents.contains(where: { $0.clientId == "antigravity" }),
              let last = previous.agents.first(where: { $0.clientId == "antigravity" })
        else { return payload }
        var merged = payload
        merged.agents.append(last)
        return merged
    }

    /// A provider that fails reports an empty snapshot, which used to blank
    /// the tile: an expired Claude token (#55) took the numbers with it, and
    /// they only came back once the user ran `claude`. Keep the last good
    /// reading instead, flagged `stale` and carrying the new error.
    ///
    /// The carried snapshot keeps its own `updatedAt`, so it dates the
    /// numbers rather than the failed attempt — which is what bounds the
    /// carry, and what lets the tile say how old they are.
    nonisolated static func carryingLastGood(
        _ payload: AgentUsagePayload, over previous: AgentUsagePayload?, now: Date
    ) -> AgentUsagePayload {
        guard let previous else { return payload }
        var merged = payload
        for index in merged.agents.indices {
            let failed = merged.agents[index]
            guard failed.error != nil, failed.windows.isEmpty,
                  let last = previous.agents.first(where: { $0.clientId == failed.clientId }),
                  !last.windows.isEmpty,
                  let readAt = parseGeneratedAt(last.updatedAt),
                  now.timeIntervalSince(readAt) < Self.staleCarrySeconds
            else { continue }
            var carried = last
            carried.error = failed.error
            carried.stale = true
            merged.agents[index] = carried
        }
        return merged
    }

    nonisolated static func parseGeneratedAt(_ value: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: value)
    }

    // MARK: - Cursor usage opt-in

    /// Mirror of the `set_cursor_usage_enabled` command plus the App.tsx
    /// effect around it: enabling fetches the event cache once (an error
    /// here means the toggle should revert — the caller flips the setting
    /// back when this returns false); disabling drops the cache so stale
    /// Cursor data stops surfacing on the next graph rebuild.
    ///
    /// Returns true when the change stuck.
    @discardableResult
    public func setCursorUsageEnabled(_ enabled: Bool) async -> Bool {
        if enabled {
            do {
                try await Task.detached(priority: .utility) {
                    try await CursorUsageFetcher.refreshCache()
                }.value
                cursorUsageError = nil
                return true
            } catch {
                cursorUsageError = "\(error)"
                return false
            }
        } else {
            await Task.detached(priority: .utility) {
                CursorUsageFetcher.clearCache()
            }.value
            cursorUsageError = nil
            return true
        }
    }
}
