import Foundation
import SQLite3
import Testing

@testable import Collector

@Suite struct AntigravityColdWALTests {
    @Test func readsCheckpointedWALWithoutCreatingSidecars() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokcat-cold-wal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // These characters must stay in the filename when opening a SQLite URI.
        let path = folder.appendingPathComponent("cold ?#% 한글.db").path
        try makeCheckpointedWAL(path)
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(Array(original[18..<20]) == [2, 2])
        let version = try #require(SQLiteFileVersion(path: path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)

        let messages = try #require(AntigravityParser.parseDB(path, now: 1_800_000_000_000))
        #expect(messages.count == 1)
        #expect(messages.first?.tokens.input == 42)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
        #expect(SQLiteFileVersion(path: path) == version)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 1)
    }

    @Test func coldFallbackRejectsJournalsAndReplacedMainFiles() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokcat-cold-wal-guards-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("closed.db").path
        try makeCheckpointedWAL(path)
        let version = try #require(SQLiteFileVersion.checkpointedWAL(atPath: path))
        for suffix in ["-wal", "-shm", "-journal"] {
            let sidecar = URL(fileURLWithPath: path + suffix)
            try Data().write(to: sidecar)
            #expect(SQLiteFileVersion.checkpointedWAL(atPath: path) == nil)
            try FileManager.default.removeItem(at: sidecar)
        }
        let replacement = folder.appendingPathComponent("replacement.db")
        try FileManager.default.copyItem(atPath: path, toPath: replacement.path)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: replacement.path, toPath: path)
        #expect(SQLiteFileVersion.checkpointedWAL(atPath: path) != version)
    }

    @Test func activeWALStillIncludesCommittedGenerations() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokcat-active-wal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("active.db").path
        try makeCheckpointedWAL(path)
        var writer: OpaquePointer?
        guard sqlite3_open(path, &writer) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(writer) }
        guard sqlite3_exec(writer,
            "INSERT INTO gen_metadata VALUES (1, X'0A042202102B');", nil, nil, nil) == SQLITE_OK
        else { throw CocoaError(.fileWriteUnknown) }

        #expect(SQLiteFileVersion.checkpointedWAL(atPath: path) == nil)
        let messages = try #require(AntigravityParser.parseDB(path, now: 1_800_000_000_000))
        #expect(messages.map(\.tokens.input) == [42, 43])
    }

    private func makeCheckpointedWAL(_ path: String) throws {
        let source = URL(fileURLWithPath: path + ".source")
        defer {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: source.path + suffix)
            }
        }
        var db: OpaquePointer?
        guard sqlite3_open(source.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        // Synthetic protobuf: chatModel #1 → usage #4 → input #2 = 42.
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE gen_metadata (idx INTEGER, data BLOB);
            INSERT INTO gen_metadata VALUES (0, X'0A042202102A');
            """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.copyItem(at: source, to: URL(fileURLWithPath: path))
    }
}
