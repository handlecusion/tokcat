import Foundation
import SQLite3
import Testing

@testable import Collector

@Suite struct AntigravityTailTests {
    @Test func coldTickSeedsRecentIDEAndCLIUsage() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Int64(1_781_502_800_000)
        let cli = try makeDatabase(in: home, source: "antigravity-cli")
        defer { sqlite3_close(cli) }
        let ide = try makeDatabase(in: home, source: "antigravity")
        defer { sqlite3_close(ide) }
        try insert(into: cli, index: 0, id: "old", time: now - 3_601_000)
        try insert(into: cli, index: 1, id: "shared", time: now - 3_000)
        try insert(into: ide, index: 0, id: "shared", time: now - 2_000)
        try insert(into: ide, index: 1, id: "ide", time: now - 1_000)

        let tailer = UsageTailer(config: UsageTailerConfig(simulatedHome: home.path, nowMs: { now }))
        #expect(await tailer.tick() == 2)
        #expect(await tailer.tick() == 0)
        let events = await tailer.eventsSnapshot()
        #expect(events.map(\.tsMs) == [now - 3_000, now - 1_000])
        #expect(events.allSatisfy { $0 == UsageEvent(
            tsMs: $0.tsMs, client: "antigravity", agent: "main", model: "gemini-3-flash-preview",
            input: 12, output: 7, cacheRead: 8, cacheWrite: 2) })
        let live = await tailer.liveSnapshot(windowSecs: 600)
        #expect(live.recentTokensByClient == ["antigravity": 58])
        #expect(live.buckets.first?.messages == 2)
    }

    @Test func seesCommittedGenerationsInWALAndSkipsCheckpointReplay() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Int64(1_781_502_800_000)
        let writer = try makeDatabase(in: home, source: "antigravity-cli", wal: true)
        defer { sqlite3_close(writer) }
        try sql(writer, "PRAGMA wal_checkpoint(TRUNCATE)")
        let path = databaseURL(in: home, source: "antigravity-cli").path
        let mainFileDate = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        let tailer = UsageTailer(config: UsageTailerConfig(simulatedHome: home.path, nowMs: { now }))
        #expect(await tailer.tick() == 0)

        try sql(writer, "BEGIN IMMEDIATE")
        try insert(into: writer, index: 0, id: "committed", time: now)
        #expect(await tailer.tick() == 0)
        try sql(writer, "COMMIT")
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date == mainFileDate)
        #expect(await tailer.tick() == 1)
        #expect(await tailer.tick() == 0)

        try sql(writer, "PRAGMA wal_checkpoint(TRUNCATE)")
        #expect(await tailer.tick() == 0)
        #expect(await tailer.eventsSnapshot().count == 1)
    }

    @Test func fileTimeBaselineRejectsOldRowsAndAcceptsLaterStepTimestamps() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Int64(1_781_502_800_000)
        let writer = try makeDatabase(in: home, source: "antigravity")
        defer { sqlite3_close(writer) }
        let path = databaseURL(in: home, source: "antigravity").path
        try insert(into: writer, index: 0, id: "historical-file-time", time: nil)
        try insert(into: writer, index: 1, id: "step-not-written-yet", time: nil)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: Double(now - 7_200_000) / 1_000)],
            ofItemAtPath: path)
        let tailer = UsageTailer(config: UsageTailerConfig(simulatedHome: home.path, nowMs: { now }))
        #expect(await tailer.tick() == 0)

        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: Double(now) / 1_000)],
            ofItemAtPath: path)
        #expect(await tailer.tick() == 0)

        let step = field(1, bytes: timestamp(now)) + field(20, bytes: field(3, value: 1))
        try sql(writer, "INSERT INTO steps VALUES (15, \(blob(step)))")
        #expect(await tailer.tick() == 1)
        #expect(await tailer.eventsSnapshot().map(\.tsMs) == [now])
    }

    @Test func updatesRetainedGenerationAfterAnotherEventExpires() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Int64(1_781_502_800_000)
        let clock = Clock(now)
        let writer = try makeDatabase(in: home, source: "antigravity-cli")
        defer { sqlite3_close(writer) }
        try insert(into: writer, index: 0, id: "expires", time: now - 3_599_000)
        try insert(into: writer, index: 1, id: "retained", time: now)
        let tailer = UsageTailer(config: UsageTailerConfig(
            simulatedHome: home.path, nowMs: { clock.value }))
        #expect(await tailer.tick() == 2)

        clock.value += 2_000
        #expect(await tailer.tick() == 0)
        #expect(await tailer.eventsSnapshot().map(\.tsMs) == [now])

        try sql(writer, "DELETE FROM gen_metadata WHERE idx = 1")
        try insert(into: writer, index: 1, id: "retained", time: now, input: 24)
        #expect(await tailer.tick() == 0)
        #expect(await tailer.eventsSnapshot().map(\.input) == [24])
    }

    @Test func resolvesRecentFallbackTimestampWithoutDuplicatingGeneration() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Int64(1_781_502_800_000)
        let writer = try makeDatabase(in: home, source: "antigravity")
        defer { sqlite3_close(writer) }
        try insert(into: writer, index: 0, id: "pending-time", time: nil)
        let path = databaseURL(in: home, source: "antigravity").path
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: Double(now - 120_000) / 1_000)],
            ofItemAtPath: path)
        let tailer = UsageTailer(config: UsageTailerConfig(simulatedHome: home.path, nowMs: { now }))
        #expect(await tailer.tick() == 1)
        #expect(await tailer.liveSnapshot(windowSecs: 600).recentTokensByClient.isEmpty)

        let step = field(1, bytes: timestamp(now)) + field(20, bytes: field(3, value: 0))
        try sql(writer, "INSERT INTO steps VALUES (15, \(blob(step)))")
        #expect(await tailer.tick() == 0)
        #expect(await tailer.eventsSnapshot().map(\.tsMs) == [now])
        #expect(await tailer.liveSnapshot(windowSecs: 600).recentTokensByClient == ["antigravity": 29])
    }

    @Test func separatesSixtySecondAndTenMinuteWindowsAndNoIDGenerations() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Int64(1_781_502_800_000)
        let writer = try makeDatabase(in: home, source: "antigravity-cli")
        defer { sqlite3_close(writer) }
        for (index, age) in [600_001, 600_000, 60_001, 60_000, 0].enumerated() {
            try insert(into: writer, index: index, id: "", time: now - Int64(age))
        }
        let tailer = UsageTailer(config: UsageTailerConfig(simulatedHome: home.path, nowMs: { now }))
        #expect(await tailer.tick() == 5)
        #expect(await tailer.tick() == 0)
        let snapshot = await tailer.liveSnapshot(windowSecs: 600)
        #expect(snapshot.recentTokensByClient == ["antigravity": 58])
        #expect(snapshot.windowTokensByClient == ["antigravity": 116])
        #expect(snapshot.buckets.first?.messages == 4)
    }

    @Test func retriesLockedSnapshotAndRecoversAfterDatabaseReplacement() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Int64(1_781_502_800_000)
        let path = databaseURL(in: home, source: "antigravity").path
        let tailer = UsageTailer(config: UsageTailerConfig(simulatedHome: home.path, nowMs: { now }))
        do {
            let writer = try makeDatabase(in: home, source: "antigravity")
            defer { sqlite3_close(writer) }
            try insert(into: writer, index: 0, id: "before-replace", time: now)
            try sql(writer, "BEGIN EXCLUSIVE")
            #expect(await tailer.tick() == 0)
            try sql(writer, "ROLLBACK")
            #expect(await tailer.tick() == 1)
        }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        try Data("corrupt".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        #expect(await tailer.tick() == 0)
        #expect(await tailer.eventsSnapshot().count == 1)
        try bytes.write(to: URL(fileURLWithPath: path), options: .atomic)
        #expect(await tailer.tick() == 0)
        try FileManager.default.removeItem(atPath: path)
        #expect(await tailer.tick() == 0)
        do {
            let writer = try makeDatabase(in: home, source: "antigravity")
            defer { sqlite3_close(writer) }
            try insert(into: writer, index: 0, id: "after-replace", time: now)
        }
        #expect(await tailer.tick() == 1)
        #expect(await tailer.tick() == 0)
        #expect(await tailer.eventsSnapshot().count == 2)
    }

    private final class Clock: @unchecked Sendable {
        var value: Int64

        init(_ value: Int64) {
            self.value = value
        }
    }

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokcat-antigravity-tail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func databaseURL(in home: URL, source: String) -> URL {
        home.appendingPathComponent(".gemini/\(source)/conversations/session.db")
    }

    private func makeDatabase(in home: URL, source: String, wal: Bool = false) throws -> OpaquePointer {
        let path = databaseURL(in: home, source: source)
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        let status = sqlite3_open(path.path, &db)
        do {
            try #require(status == SQLITE_OK)
            let db = try #require(db)
            if wal {
                try sql(db, "PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0")
            }
            try sql(db, """
                CREATE TABLE gen_metadata (idx INTEGER, data BLOB);
                CREATE TABLE steps (step_type INTEGER, metadata BLOB);
                """)
            return db
        } catch {
            sqlite3_close(db)
            throw error
        }
    }

    private func insert(
        into db: OpaquePointer, index: Int, id: String, time: Int64?, input: UInt64 = 12
    ) throws {
        let usage = field(2, value: input) + field(3, value: 7) + field(4, value: 2)
            + field(5, value: 8) + field(9, value: 3) + field(10, value: 4)
            + field(11, bytes: Array(id.utf8))
        var chat = field(4, bytes: usage) + field(19, bytes: Array("gemini-3-flash".utf8))
        if let time { chat += field(9, bytes: field(4, bytes: timestamp(time))) }
        try sql(db, "INSERT INTO gen_metadata VALUES (\(index), \(blob(field(1, bytes: chat))))")
    }

    private func sql(_ db: OpaquePointer, _ statement: String) throws {
        try #require(sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK)
    }

    private func timestamp(_ ms: Int64) -> [UInt8] {
        field(1, value: UInt64(ms / 1_000)) + field(2, value: UInt64(ms % 1_000) * 1_000_000)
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
            bytes.append(UInt8(remaining & 0x7f) | 0x80)
            remaining >>= 7
        }
        bytes.append(UInt8(remaining))
        return bytes
    }

    private func blob(_ bytes: [UInt8]) -> String {
        "X'\(bytes.map { String(format: "%02x", Int($0)) }.joined())'"
    }
}
