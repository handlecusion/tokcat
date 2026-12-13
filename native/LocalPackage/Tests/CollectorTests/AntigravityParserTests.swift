import DataSource
import Foundation
import SQLite3
import Testing

@testable import Collector

@Suite struct AntigravityParserTests {
    @Test func collectsAndPricesIDEAndCLIUsageWithoutCountingCopiesTwice() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try makeConversation(in: home, client: "antigravity", name: "ide", rows: [
            generation(responseID: "shared", timestamp: timestamp(seconds: 1_781_502_700)),
            generation(responseID: "ide-only", timestamp: timestamp(seconds: 1_781_502_710)),
        ])
        try makeConversation(in: home, client: "antigravity-cli", name: "cli", rows: [
            generation(responseID: "shared", timestamp: timestamp(seconds: 1_781_502_720)),
            generation(responseID: "cli-only", responseOutput: nil),
        ])

        let messages = UsageGraph.priceMessages(AntigravityParser.parse(home: home.path))
        #expect(messages.count == 3)
        #expect(messages.contains { $0.timestampMs == 1_781_502_710_000 })
        #expect(messages.contains { $0.timestampMs == 1_781_502_653_000 })
        #expect(Set(messages.map(\.client)) == ["antigravity"])
        #expect(Set(messages.map(\.modelId)) == ["gemini-3-flash-preview"])
        #expect(Set(messages.map(\.providerId)) == ["google"])
        #expect(messages.allSatisfy { $0.cost > 0 })
        for message in messages {
            #expect(message.tokens == TokenBreakdown(
                input: 120, output: 17, cacheRead: 400, cacheWrite: 24, reasoning: 13))
            #expect(message.totalTokens == 574)
        }
        #expect(buildPayload(messages).summary.totalTokens == 1_722)
    }

    @Test func recoversTurnTimestampsAndModelFromConversationMetadata() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try makeConversation(in: home, client: "antigravity-cli", name: "timestamps", rows: [
            generation(responseID: "by-response", model: nil),
            generation(responseID: nil, model: nil),
            generation(responseID: "explicit", timestamp: timestamp(
                seconds: 1_781_502_800, nanos: 125_000_000)),
            generation(responseID: "session-fallback"),
        ], steps: [
            (15, step(seconds: 1_781_502_750, responseID: "by-response", generationIndex: 8)),
            (15, step(seconds: 1_781_502_760, generationIndex: 1)),
            (15, step(seconds: 1_781_502_900, responseID: "explicit", generationIndex: 2)),
            (1, step(seconds: 1_781_502_950, responseID: "session-fallback", generationIndex: 3)),
        ])

        let messages = AntigravityParser.parse(home: home.path)
        #expect(messages.map(\.timestampMs) == [
            1_781_502_750_000, 1_781_502_760_000, 1_781_502_800_125, 1_781_502_653_000,
        ])
        #expect(Set(messages.map(\.modelId)) == ["gemini-3-flash-preview"])
    }

    @Test func skipsMalformedDatabasesAndRowsWithoutUsage() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = try makeConversation(in: home, client: "antigravity-cli", name: "valid", rows: [
            [0x0A, 0xFF],
            generation(responseID: "overflow", input: .max),
            generation(responseID: "zero", input: 0, totalOutput: 0, cacheWrite: 0,
                       cacheRead: 0, reasoning: 0, responseOutput: 0),
            generation(responseID: "valid"),
        ])
        let corrupt = url.deletingLastPathComponent().appendingPathComponent("corrupt.db")
        try Data("invalid database".utf8).write(to: corrupt)

        let messages = AntigravityParser.parse(home: home.path)
        #expect(messages.count == 1)
        #expect(messages.first?.totalTokens == 574)
    }

    @Test func acceptsInferredTurnTimeOnlyWithinKnownSession() throws {
        let ms: Int64 = 1_781_502_800_123
        let raw = withUnsafeBytes(of: ms.littleEndian) { Array($0) }
        let usage = field(4, bytes: field(2, value: 42))
        let timing = field(9, bytes: field(10, bytes: raw))
        let metadata = try #require(AntigravityMetadata(Data(field(1, bytes: usage + timing))))
        #expect(metadata.generation(createdAt: ms - 1000, now: ms)?.timestamp == ms)
        #expect(metadata.generation(createdAt: nil, now: ms)?.timestamp == nil)
        #expect(metadata.generation(createdAt: ms + 86_400_000, now: ms + 90_000_000)?.timestamp == nil)
    }

    @Test func preservesIdenticalTurnsWithoutResponseIDs() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let row = generation(responseID: nil, model: "gemini-3-flash")
        try makeConversation(in: home, client: "antigravity", name: "turns", rows: [row, row])
        let messages = UsageGraph.priceMessages(AntigravityParser.parse(home: home.path))
        #expect(messages.count == 2)
        #expect(messages.allSatisfy { $0.modelId == "gemini-3-flash-preview" })
    }

    @Test func relocatedCLIHomeKeepsDefaultIDEPath() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let custom = home.appendingPathComponent("custom")
        try makeConversation(in: home, client: "antigravity", name: "ide",
                             rows: [generation(responseID: "ide")])
        try makeConversation(in: custom, client: "antigravity-cli", name: "cli",
                             rows: [generation(responseID: "cli")])
        let messages = AntigravityParser.parse(
            home: home.path, cliHome: custom.appendingPathComponent(".gemini").path)
        #expect(messages.count == 2)
    }

    @Test func cacheReadsWALCommitsAndEvictsVanishedConversations() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let ide = try makeConversation(in: home, client: "antigravity", name: "ide", rows: [
            generation(responseID: "ide"),
        ])
        let cli = try makeConversation(in: home, client: "antigravity-cli", name: "cli", rows: [
            generation(responseID: "cli"),
        ])
        var writer: OpaquePointer?
        defer { sqlite3_close(writer) }
        #expect(sqlite3_open(cli.path, &writer) == SQLITE_OK)
        try execute("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            UPDATE gen_metadata SET size = size + 1 WHERE idx = 0;
            """, on: writer)
        let cache = UsageCache()

        func refresh() -> [String?] {
            cache.beginRun()
            defer { cache.endRun() }
            return AntigravityParser.parse(home: home.path, cache: cache).map(\.dedupKey)
        }

        let initial = refresh()
        #expect(initial == ["antigravity:response:cli", "antigravity:response:ide"])
        #expect(refresh() == initial)
        #expect(cache.missCount == 2)

        let mainFile = try Data(contentsOf: cli)
        let next = generation(responseID: "wal")
        try execute("INSERT INTO gen_metadata VALUES (1, \(blobLiteral(next)), \(next.count));", on: writer)
        #expect(try Data(contentsOf: cli) == mainFile)
        let updated = refresh()
        #expect(updated == [
            "antigravity:response:cli", "antigravity:response:wal", "antigravity:response:ide",
        ])
        #expect(cache.missCount == 3)
        #expect(refresh() == updated)
        #expect(cache.missCount == 3)

        try execute("PRAGMA wal_checkpoint(TRUNCATE);", on: writer)
        #expect(refresh() == updated)
        #expect(cache.missCount == 4)
        try FileManager.default.removeItem(at: ide)
        #expect(refresh() == Array(updated.dropLast()))
        #expect(cache.entryCount == 1)
    }

    @Test func cacheRetriesDatabaseReadAfterExclusiveLock() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = try makeConversation(in: home, client: "antigravity", name: "locked", rows: [
            generation(responseID: "locked"),
        ])
        var writer: OpaquePointer?
        defer { sqlite3_close(writer) }
        #expect(sqlite3_open(url.path, &writer) == SQLITE_OK)
        let version = try #require(SQLiteFileVersion(path: url.path))
        try execute("BEGIN EXCLUSIVE;", on: writer)

        let cache = UsageCache()
        #expect(AntigravityParser.parse(home: home.path, cache: cache).isEmpty)
        #expect(cache.entryCount == 0)
        try execute("ROLLBACK;", on: writer)
        #expect(SQLiteFileVersion(path: url.path) == version)

        #expect(AntigravityParser.parse(home: home.path, cache: cache).count == 1)
        #expect(cache.missCount == 2)
        #expect(cache.entryCount == 1)
    }

    @Test func cacheRefreshesAnInferredTimestampWhenItBecomesPlausible() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let inferred: Int64 = 1_781_506_653_100
        let acceptedAt = inferred - 3_600_000
        let timestamp = timestamp(seconds: 1_781_506_653, nanos: 100_000_000)
        let usage = field(4, bytes: field(2, value: 42))
        let timing = field(9, bytes: field(10, bytes: timestamp))
        try makeConversation(in: home, client: "antigravity", name: "future", rows: [
            field(1, bytes: usage + timing),
        ])
        let cache = UsageCache()

        func parsedTimestamp(at now: Int64) -> Int64? {
            AntigravityParser.parse(home: home.path, cache: cache, now: now).first?.timestampMs
        }

        #expect(parsedTimestamp(at: acceptedAt - 2) == 1_781_502_653_000)
        #expect(parsedTimestamp(at: acceptedAt - 1) == 1_781_502_653_000)
        #expect(cache.missCount == 1)
        #expect(parsedTimestamp(at: acceptedAt) == inferred)
        #expect(cache.missCount == 2)
        #expect(parsedTimestamp(at: acceptedAt - 1) == 1_781_502_653_000)
    }

    @Test func cacheDetectsSameSizeReplacementAndRecoversAfterCorruption() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = try makeConversation(in: home, client: "antigravity", name: "replaced", rows: [
            generation(responseID: "original"),
        ])
        let replacement = try makeConversation(in: home, client: "antigravity", name: "staging", rows: [
            generation(responseID: "replaced"),
        ])
        let replacementBytes = try Data(contentsOf: replacement)
        let originalAttributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let originalBytes = try Data(contentsOf: url)
        try #require(replacementBytes.count == originalBytes.count)
        try FileManager.default.removeItem(at: replacement)
        let cache = UsageCache()
        let now: Int64 = 1_781_502_800_000
        func refresh() -> [String?] {
            cache.beginRun()
            defer { cache.endRun() }
            return AntigravityParser.parse(home: home.path, cache: cache, now: now).map(\.dedupKey)
        }
        #expect(refresh() == ["antigravity:response:original"])
        try replacementBytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.modificationDate: try #require(originalAttributes[.modificationDate])], ofItemAtPath: url.path)
        #expect(refresh() == ["antigravity:response:replaced"])
        try Data("corrupt".utf8).write(to: url, options: .atomic)
        #expect(refresh().isEmpty)
        #expect(cache.entryCount == 0)
        try replacementBytes.write(to: url, options: .atomic)
        #expect(refresh() == ["antigravity:response:replaced"])
        try FileManager.default.removeItem(at: url)
        #expect(refresh().isEmpty)
        #expect(cache.entryCount == 0)
        try replacementBytes.write(to: url, options: .atomic)
        #expect(refresh() == ["antigravity:response:replaced"])
    }

    @Test func concurrentDatabaseParsingPreservesAllIndependentGenerationsAndCacheHits() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        for index in 0..<24 {
            try makeConversation(in: home, client: index.isMultiple(of: 2) ? "antigravity" : "antigravity-cli",
                name: "agent-\(index)", rows: [generation(responseID: "agent-\(index)")])
        }
        let cache = UsageCache()
        let start = Date()
        let cold = AntigravityParser.parse(home: home.path, cache: cache)
        let coldTime = Date().timeIntervalSince(start)
        let warmStart = Date()
        let warm = AntigravityParser.parse(home: home.path, cache: cache)
        let warmTime = Date().timeIntervalSince(warmStart)
        #expect(cold.count == 24)
        #expect(Set(cold.compactMap(\.dedupKey)).count == 24)
        #expect(cold.map(\.dedupKey) == warm.map(\.dedupKey))
        #expect(cache.missCount == 24)
        print("Antigravity 24-database cold=\(coldTime)s warm=\(warmTime)s misses=\(cache.missCount)")
    }

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokcat-antigravity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    @discardableResult
    private func makeConversation(
        in home: URL, client: String, name: String, rows: [[UInt8]],
        steps: [(type: Int, metadata: [UInt8])] = []
    ) throws -> URL {
        let directory = home.appendingPathComponent(".gemini/\(client)/conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(name).db")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }

        let trajectory = field(2, bytes: timestamp(seconds: 1_781_502_653))
        try execute("""
            CREATE TABLE gen_metadata (idx INTEGER, data BLOB, size INTEGER);
            CREATE TABLE trajectory_metadata_blob (id TEXT, data BLOB);
            CREATE TABLE steps (idx INTEGER, step_type INTEGER, metadata BLOB);
            INSERT INTO trajectory_metadata_blob VALUES ('main', \(blobLiteral(trajectory)));
            """, on: db)
        for (index, row) in rows.enumerated() {
            try execute("INSERT INTO gen_metadata VALUES (\(index), \(blobLiteral(row)), \(row.count));", on: db)
        }
        for (index, step) in steps.enumerated() {
            try execute("INSERT INTO steps VALUES (\(index), \(step.type), \(blobLiteral(step.metadata)));", on: db)
        }
        return url
    }

    private func execute(_ sql: String, on db: OpaquePointer?) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func generation(
        responseID: String?, model: String? = "gemini-3-flash-preview", timestamp: [UInt8]? = nil,
        input: UInt64 = 120, totalOutput: UInt64 = 30, cacheWrite: UInt64 = 24,
        cacheRead: UInt64 = 400, reasoning: UInt64 = 13, responseOutput: UInt64? = 17
    ) -> [UInt8] {
        var usage = field(1, value: 1_132) // Model enum.
        usage += field(2, value: input)
        usage += field(3, value: totalOutput)
        usage += field(4, value: cacheWrite)
        usage += field(5, value: cacheRead)
        usage += field(9, value: reasoning)
        if let responseOutput { usage += field(10, value: responseOutput) }
        if let responseID { usage += field(11, bytes: Array(responseID.utf8)) }

        var chat = field(4, bytes: usage)
        if let timestamp {
            chat += field(9, bytes: field(4, bytes: timestamp))
        } else {
            chat += field(9, bytes: field(10, bytes: Array("prompt cache metadata".utf8)))
        }
        if let model { chat += field(19, bytes: Array(model.utf8)) }
        chat += field(21, bytes: Array("Gemini Flash".utf8))
        return field(1, bytes: chat)
    }

    private func step(seconds: UInt64, responseID: String? = nil, generationIndex: UInt64) -> [UInt8] {
        var metadata = field(1, bytes: timestamp(seconds: seconds))
        if let responseID { metadata += field(9, bytes: field(11, bytes: Array(responseID.utf8))) }
        return metadata + field(20, bytes: field(3, value: generationIndex))
    }

    private func timestamp(seconds: UInt64, nanos: UInt64 = 0) -> [UInt8] {
        field(1, value: seconds) + field(2, value: nanos)
    }

    private func field(_ number: UInt64, value: UInt64) -> [UInt8] {
        varint(number << 3) + varint(value)
    }

    private func field(_ number: UInt64, bytes: [UInt8]) -> [UInt8] {
        varint((number << 3) | 2) + varint(UInt64(bytes.count)) + bytes
    }

    private func varint(_ value: UInt64) -> [UInt8] {
        var remaining = value
        var bytes: [UInt8] = []
        while remaining >= 0x80 {
            bytes.append(UInt8(remaining & 0x7F) | 0x80)
            remaining >>= 7
        }
        bytes.append(UInt8(remaining))
        return bytes
    }

    private func blobLiteral(_ bytes: [UInt8]) -> String {
        "X'\(bytes.map { String(format: "%02x", Int($0)) }.joined())'"
    }
}
