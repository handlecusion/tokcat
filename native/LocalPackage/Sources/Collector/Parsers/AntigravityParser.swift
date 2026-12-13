import Foundation

enum AntigravityParser: UsageParser {
    static let clientName = "antigravity"

    static var cliHome: String? {
        ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"].flatMap {
            rustTrim($0).isEmpty ? nil : $0
        }
    }

    static func parse(_ cache: UsageCache?) -> [UsageMessage] {
        guard let home = homeDir() else { return [] }
        return parse(home: home, cliHome: cliHome, cache: cache)
    }

    static func conversationRoots(home: String, cliHome: String?) -> [String] {
        let geminiHome = joinPath(home, ".gemini")
        return [
            joinPath(cliHome ?? geminiHome, "antigravity-cli/conversations"),
            joinPath(geminiHome, "antigravity/conversations"),
        ]
    }

    static func parse(
        home: String, cliHome: String? = nil, cache: UsageCache? = nil, now: Int64 = nowMs()
    ) -> [UsageMessage] {
        let files = conversationRoots(home: home, cliHome: cliHome).flatMap { root in
            collectFiles(root) { rustExtension($0) == "db" }
        }
        return parseFilesInOrder(files) { path in
            guard let cache else { return parseDB(path, now: now) ?? [] }
            return cache.databaseMessages(for: path, now: now) {
                guard let snapshot = parseDBSnapshot(path, now: now) else { return nil }
                return UsageCache.ParsedDatabase(
                    messages: snapshot.generations.map(\.message), refreshAt: snapshot.refreshAt)
            }
        }
    }

    struct Generation {
        var message: UsageMessage
        var usesFallbackTimestamp: Bool
        var usesFileTimestamp: Bool
    }

    struct DatabaseSnapshot {
        var generations: [Generation]
        var refreshAt: Int64?
    }

    static func parseDB(_ path: String, now: Int64) -> [UsageMessage]? {
        parseDBSnapshot(path, now: now)?.generations.map(\.message)
    }

    static func parseDBSnapshot(_ path: String, now: Int64) -> DatabaseSnapshot? {
        if let snapshot = readDBSnapshot(path, now: now, db: SQLiteDatabase(readOnlyAtPath: path)) {
            return snapshot
        }
        // Closed, checkpointed WAL databases may have no sidecars. The macOS
        // SQLite then fails a normal read-only query with SQLITE_CANTOPEN.
        // Immutable is safe only if no writer changed the file or introduced a
        // journal while we read; otherwise discard the result and retry later.
        guard let version = SQLiteFileVersion.checkpointedWAL(atPath: path),
            let snapshot = readDBSnapshot(path, now: now, db: SQLiteDatabase(immutableAtPath: path)),
            SQLiteFileVersion.checkpointedWAL(atPath: path) == version
        else { return nil }
        return snapshot
    }

    private static func readDBSnapshot(
        _ path: String, now: Int64, db: SQLiteDatabase?
    ) -> DatabaseSnapshot? {
        // A read transaction gives all three queries the same view of the WAL.
        guard let db, let begin = db.prepare("BEGIN"),
            !begin.step(), begin.reachedEnd,
            let rows = db.prepare("SELECT idx, data, rowid FROM gen_metadata ORDER BY idx, rowid")
                ?? db.prepare("SELECT idx, data, NULL FROM gen_metadata ORDER BY idx"),
            let steps = readStepTimestamps(db)
        else { return nil }

        var createdAt: Int64?
        if let metadata = db.prepare("SELECT data FROM trajectory_metadata_blob LIMIT 1") {
            while metadata.step() {
                createdAt = metadata.blob(0).flatMap(AntigravityMetadata.createdAt)
            }
            guard metadata.reachedEnd else { return nil }
        } else if db.lastErrorCode != SQLiteDatabase.schemaError {
            return nil
        }

        let fallback = createdAt ?? fileModifiedTimestampMs(path)
        let session = rustFileStem(path) ?? path
        var models = SessionModels()
        var generations: [(generation: Generation, label: String?)] = []
        var seen = Set<String>()
        var refreshAt: Int64?

        while rows.step() {
            guard let data = rows.blob(1), let metadata = AntigravityMetadata(data) else {
                continue
            }
            let model = metadata.model.map(canonicalModel)
            let label = metadata.label
            models.record(model: model, label: label)

            guard let generation = metadata.generation(createdAt: createdAt, now: now) else {
                continue
            }
            if let candidate = generation.refreshAt {
                refreshAt = min(refreshAt ?? candidate, candidate)
            }

            let index = rows.i64(0)
            let timestamp =
                generation.timestamp
                ?? generation.responseID.flatMap { steps.byResponseID[$0] }
                ?? index.flatMap { steps.byIndex[$0] }
            let key: String
            if let responseID = generation.responseID {
                // The same response can appear in both the CLI and IDE stores.
                key = "antigravity:response:\(responseID)"
            } else if let index {
                key = "antigravity:session:\(session):generation:\(index)"
            } else if let rowID = rows.i64(2) {
                key = "antigravity:database:\(path):rowid:\(rowID)"
            } else {
                key = "antigravity:database:\(path):row:\(generations.count)"
            }
            guard seen.insert(key).inserted else { continue }

            var message = UsageMessage(
                client: clientName, modelId: model ?? "unknown", providerId: "",
                timestampMs: timestamp ?? fallback, tokens: generation.tokens, cost: 0)
            message.dedupKey = key
            let row = Generation(
                message: message, usesFallbackTimestamp: timestamp == nil,
                usesFileTimestamp: timestamp == nil && createdAt == nil)
            generations.append((row, label))
        }
        guard rows.reachedEnd else { return nil }

        let soleModel = models.soleModel
        return DatabaseSnapshot(generations: generations.map { row in
            var generation = row.generation
            if !isConcreteModel(generation.message.modelId) {
                if let label = row.label {
                    generation.message.modelId = models.model(for: label) ?? displayModel(label) ?? "unknown"
                } else {
                    generation.message.modelId = soleModel ?? "unknown"
                }
            }
            return generation
        }, refreshAt: refreshAt)
    }

    private struct StepTimestamps {
        var byResponseID: [String: Int64] = [:]
        var byIndex: [Int64: Int64] = [:]
    }

    private static func readStepTimestamps(_ db: SQLiteDatabase) -> StepTimestamps? {
        var timestamps = StepTimestamps()
        let query = "SELECT metadata FROM steps WHERE step_type = 15 AND metadata IS NOT NULL"
        guard let rows = db.prepare(query) else {
            return db.lastErrorCode == SQLiteDatabase.schemaError ? timestamps : nil
        }
        while rows.step() {
            guard let data = rows.blob(0), let step = AntigravityMetadata.step(data) else {
                continue
            }
            if let id = step.responseID { timestamps.byResponseID[id] = step.timestamp }
            if let index = step.index { timestamps.byIndex[index] = step.timestamp }
        }
        return rows.reachedEnd ? timestamps : nil
    }

    // Continuation turns can omit the response model while keeping the display label.
    // A label identifies a model only when it consistently accompanies the same ID.
    private struct SessionModels {
        private var models = Set<String>()
        private var modelsByLabel: [String: Set<String>] = [:]

        mutating func record(model: String?, label: String?) {
            if let label, modelsByLabel[label] == nil { modelsByLabel[label] = [] }
            guard let model, AntigravityParser.isConcreteModel(model) else { return }
            models.insert(model)
            if let label { modelsByLabel[label, default: []].insert(model) }
        }

        func model(for label: String) -> String? {
            guard let matches = modelsByLabel[label], matches.count == 1 else { return nil }
            return matches.first
        }

        var soleModel: String? {
            guard models.count == 1, modelsByLabel.values.allSatisfy({ $0.count == 1 }) else {
                return nil
            }
            return models.first
        }
    }

    private static func isConcreteModel(_ model: String) -> Bool {
        model != "unknown" && model != "gemini-default"
    }

    private static func displayModel(_ label: String) -> String? {
        switch rustTrim(label) {
        case "Gemini 3.5 Flash (Low)": return "gemini-3.5-flash-extra-low"
        case "Gemini 3.5 Flash (Medium)": return "gemini-3.5-flash-medium"
        case "Gemini 3.5 Flash (High)": return "gemini-3.5-flash-high"
        default: return nil
        }
    }

    // Machine IDs and legacy aliases emitted in Antigravity response metadata.
    private static func canonicalModel(_ raw: String) -> String {
        let model = normalizeModelId(raw)
        switch model {
        case "gemini-pro-default", "gemini-pro-agent", "model_placeholder_m16",
            "model_placeholder_m36", "model_placeholder_m37":
            return "gemini-3.1-pro"
        case "gemini-3-flash", "gemini-3-flash-c", "model_placeholder_m18",
            "model_placeholder_m47", "model_placeholder_m84":
            return "gemini-3-flash-preview"
        case "gemini-3-flash-a", "gemini-3-flash-agent", "gemini-3-flash-b",
            "model_placeholder_m132", "model_placeholder_m133":
            return "gemini-3.5-flash-high"
        case "gemini-3.5-flash-low", "model_placeholder_m20": return "gemini-3.5-flash-medium"
        case "model_placeholder_m187": return "gemini-3.5-flash-extra-low"
        case "gemini-flash-worker-agy", "model_placeholder_m669", "model_placeholder_m525",
            "model_placeholder_m526", "model_placeholder_m527", "model_placeholder_m528":
            return "gemini-4-hydrogen"
        case "gemini-pro-orchestrator-neon", "model_placeholder_m537", "model_placeholder_m532",
            "model_placeholder_m533", "model_placeholder_m534", "model_placeholder_m535":
            return "gemini-4-neon"
        case "gemini-pro-orchestrator", "model_placeholder_m667", "model_placeholder_m427",
            "model_placeholder_m437", "model_placeholder_m438":
            return "gemini-4-carbon"
        case "gemini-pro-orchestrator-argon", "gemini-pro-orchestrator-g1-pro",
            "model_placeholder_m668", "model_placeholder_m681", "model_placeholder_m417",
            "model_placeholder_m418", "model_placeholder_m419":
            return "gemini-4-argon"
        case "model_placeholder_m26", "claude-opus-4.6-thinking", "claude-opus-4-6-thinking":
            return "claude-opus-4-6"
        case "model_placeholder_m35", "claude-sonnet-4.6-thinking", "claude-sonnet-4-6-thinking":
            return "claude-sonnet-4-6"
        case "model_openai_gpt_oss_120b_medium": return "gpt-oss-120b-medium"
        default: return model
        }
    }
}
