import Foundation

/// In-memory per-file parse cache for the collector. Owned by DashboardStore so the 30-minute
/// auto-refresh and manual refreshes only re-parse files that changed;
/// tokcat-dump / parity runs pass no cache and stay cold.
///
/// Parsers supply the inputs that affect their result. For Antigravity the
/// SQLite database and its write-ahead log are both inputs.
///
/// Entries for paths not seen during a run are evicted at the end of that
/// run (beginRun/endRun bracket one collectMessages pass). Never persisted.
public final class UsageCache: @unchecked Sendable {
    private enum Version: Equatable {
        case file(size: Int64, mtimeNs: Int64)
        case sqlite(SQLiteFileVersion)
    }

    struct ParsedDatabase {
        var messages: [UsageMessage]
        var refreshAt: Int64? = nil
    }

    private struct Entry {
        var version: Version
        var result: ParsedDatabase
        var parsedAt: Int64?

        func matches(_ version: Version, now: Int64?) -> Bool {
            guard self.version == version else { return false }
            guard let now else { return true }
            return now >= (parsedAt ?? .min) && now < (result.refreshAt ?? .max)
        }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var touched: Set<String> = []
    /// Test hook: total number of cache-miss parses performed.
    private(set) var missCount = 0

    public init() {}

    func beginRun() {
        lock.lock()
        touched.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Evict entries whose files were not seen this run (vanished files).
    func endRun() {
        lock.lock()
        if entries.count != touched.count {
            entries = entries.filter { touched.contains($0.key) }
        }
        lock.unlock()
    }

    var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// Return cached messages for `path` when its (size, mtime-ns) is
    /// unchanged; otherwise run `parse` and cache the result. The stat is
    /// taken BEFORE parsing so a file growing mid-parse invalidates on the
    /// next run rather than caching new metadata over old content.
    func messages(for path: String, parse: (String) -> [UsageMessage]) -> [UsageMessage] {
        var sb = stat()
        guard stat(path, &sb) == 0 else {
            // Unreadable/vanished: don't cache; parse decides (returns []).
            return parse(path)
        }
        let size = Int64(sb.st_size)
        let mtimeNs =
            Int64(sb.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(sb.st_mtimespec.tv_nsec)

        let version = Version.file(size: size, mtimeNs: mtimeNs)
        return messages(for: path, version: version) {
            ParsedDatabase(messages: parse(path))
        }
    }

    /// WAL commits can change the snapshot without modifying the main file.
    /// Read failures are retried even if both files keep the same metadata.
    func databaseMessages(for path: String, now: Int64, parse: () -> ParsedDatabase?)
        -> [UsageMessage]
    {
        guard let version = SQLiteFileVersion(path: path) else { return parse()?.messages ?? [] }
        return messages(for: path, version: .sqlite(version), now: now, parse: parse)
    }

    private func messages(
        for path: String, version: Version, now: Int64? = nil, parse: () -> ParsedDatabase?
    ) -> [UsageMessage] {
        lock.lock()
        if let entry = entries[path], entry.matches(version, now: now) {
            touched.insert(path)
            lock.unlock()
            return entry.result.messages
        }
        missCount += 1
        lock.unlock()

        guard let result = parse() else { return [] }
        lock.lock()
        touched.insert(path)
        entries[path] = Entry(version: version, result: result, parsedAt: now)
        lock.unlock()
        return result.messages
    }
}

/// Parse `files` concurrently (per-file parses are independent) and return
/// the concatenation IN THE GIVEN ORDER — dedup downstream is first-wins, so
/// per-client file order (path-sorted) must be preserved exactly.
func parseFilesInOrder(
    _ files: [String],
    cache: UsageCache?,
    _ parseFile: @escaping @Sendable (String) -> [UsageMessage]
) -> [UsageMessage] {
    parseFilesInOrder(files) { path in
        if let cache { return cache.messages(for: path, parse: parseFile) }
        return parseFile(path)
    }
}

func parseFilesInOrder(
    _ files: [String], _ parseOne: @escaping @Sendable (String) -> [UsageMessage]
) -> [UsageMessage] {
    if files.count <= 1 {
        return files.flatMap(parseOne)
    }

    final class Slots: @unchecked Sendable {
        let lock = NSLock()
        var results: [[UsageMessage]]
        init(count: Int) { results = Array(repeating: [], count: count) }
        func set(_ index: Int, _ value: [UsageMessage]) {
            lock.lock()
            results[index] = value
            lock.unlock()
        }
    }

    let slots = Slots(count: files.count)
    DispatchQueue.concurrentPerform(iterations: files.count) { index in
        slots.set(index, parseOne(files[index]))
    }

    var out: [UsageMessage] = []
    out.reserveCapacity(slots.results.reduce(0) { $0 + $1.count })
    for messages in slots.results {
        out.append(contentsOf: messages)
    }
    return out
}
