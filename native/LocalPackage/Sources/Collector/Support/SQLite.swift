import Foundation
import SQLite3

// Minimal SQLite C-API wrapper mirroring the rusqlite usage in
// usage_graph.rs: read-only + no-mutex open, prepare, step, and the strict
// per-column type conversions rusqlite's FromSql applies (an INTEGER column
// value is required for i64/i32, INTEGER-or-REAL for f64, TEXT for String, BLOB for Data;
// anything else fails the row, which the Rust code then skips via
// `rows.flatten()`).

final class SQLiteDatabase {
    private(set) var handle: OpaquePointer?
    var lastErrorCode: Int32 { sqlite3_errcode(handle) }

    static let schemaError = SQLITE_ERROR

    /// `Connection::open_with_flags(path, READ_ONLY | NO_MUTEX)`.
    /// Fails soft (nil) on any error, like the parsers' early returns.
    convenience init?(readOnlyAtPath path: String) {
        self.init(filename: path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX)
    }

    /// Only for a checkpointed main file whose version the caller validates
    /// before and after reading. Immutable skips SQLite's locks and WAL lookup.
    convenience init?(immutableAtPath path: String) {
        let uri = URL(fileURLWithPath: path).absoluteString + "?immutable=1"
        self.init(filename: uri, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI)
    }

    private init?(filename: String, flags: Int32) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(filename, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close_v2(db)
            return nil
        }
        // rusqlite verifies the connection is usable on open; a corrupt or
        // non-database file fails at prepare time either way.
        handle = db
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    func prepare(_ sql: String) -> SQLiteStatement? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        return SQLiteStatement(stmt)
    }
}

final class SQLiteStatement {
    let stmt: OpaquePointer
    private(set) var reachedEnd = false

    init(_ stmt: OpaquePointer) {
        self.stmt = stmt
    }

    deinit {
        sqlite3_finalize(stmt)
    }

    /// True while a row is available; any error ends iteration, matching the
    /// Rust `rows.flatten()` loops which stop at the first step error.
    func step() -> Bool {
        let result = sqlite3_step(stmt)
        reachedEnd = result == SQLITE_DONE
        return result == SQLITE_ROW
    }

    /// rusqlite `row.get::<_, i64>`: INTEGER storage class only.
    func i64(_ index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) == SQLITE_INTEGER else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    /// rusqlite `row.get::<_, i32>`: INTEGER storage class, must fit i32.
    func i32(_ index: Int32) -> Int32? {
        guard let value = i64(index) else { return nil }
        return Int32(exactly: value)
    }

    /// rusqlite `row.get::<_, f64>`: INTEGER or REAL storage class.
    func f64(_ index: Int32) -> Double? {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_INTEGER: return Double(sqlite3_column_int64(stmt, index))
        case SQLITE_FLOAT: return sqlite3_column_double(stmt, index)
        default: return nil
        }
    }

    /// rusqlite `row.get::<_, String>`: TEXT storage class only.
    func text(_ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) == SQLITE_TEXT,
            let cString = sqlite3_column_text(stmt, index)
        else { return nil }
        return String(cString: cString)
    }

    /// BLOB storage class only. Copy SQLite's buffer before stepping again.
    func blob(_ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) == SQLITE_BLOB else { return nil }
        let bytes = sqlite3_column_blob(stmt, index)
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return Data() }
        guard let bytes else { return nil }
        return Data(bytes: bytes, count: count)
    }
}

/// The on-disk inputs that can change the contents of a read-only snapshot.
/// The shared-memory sidecar is a WAL index and can change on read alone.
struct SQLiteFileVersion: Equatable {
    struct Identity: Equatable {
        var device: dev_t
        var inode: ino_t
    }

    private struct File: Equatable {
        var identity: Identity
        var size: off_t
        var modifiedSeconds: Int
        var modifiedNanoseconds: Int
        var changedSeconds: Int
        var changedNanoseconds: Int

        init(_ info: stat) {
            identity = Identity(device: info.st_dev, inode: info.st_ino)
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private let main: File
    private let wal: File?

    var identity: Identity { main.identity }

    /// Apple's SQLite cannot always read a closed WAL database without its
    /// sidecars. Never ignore a WAL or recovery journal that may contain data.
    static func checkpointedWAL(atPath path: String) -> SQLiteFileVersion? {
        guard let version = SQLiteFileVersion(path: path) else { return nil }
        for suffix in ["-wal", "-shm", "-journal"] {
            var info = stat()
            guard lstat(path + suffix, &info) != 0, errno == ENOENT else { return nil }
        }
        guard let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 20), header.count == 20,
            header.prefix(16) == Data("SQLite format 3\0".utf8),
            header[18] == 2, header[19] == 2
        else { return nil }
        return version
    }

    init?(path: String) {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        main = File(info)

        if stat(path + "-wal", &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            wal = File(info)
        } else {
            guard errno == ENOENT else { return nil }
            wal = nil
        }
    }
}

/// Port of sqlite_table_columns (usage_graph.rs:2191-2203).
func sqliteTableColumns(_ db: SQLiteDatabase, table: String) -> Set<String> {
    var columns = Set<String>()
    guard let stmt = db.prepare("PRAGMA table_info(\(table))") else { return columns }
    while stmt.step() {
        if let name = stmt.text(1) {
            columns.insert(name)
        }
    }
    return columns
}

/// Port of sqlite_column_or (usage_graph.rs:2205-2211).
func sqliteColumnOr(_ columns: Set<String>, _ name: String, _ fallback: String) -> String {
    columns.contains(name) ? "COALESCE(\(name), \(fallback))" : fallback
}
