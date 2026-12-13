import DataSource
import Foundation

/// Protobuf records stored in Antigravity's SQLite conversation databases.
// Field numbers follow Tokscale's sessions/antigravity_cli.rs (292f84c).
struct AntigravityMetadata {
    private let fields: ProtoMessage

    init?(_ data: Data) {
        guard let chat = ProtoMessage(data).messages[1] else { return nil }
        fields = ProtoMessage(chat)
    }

    var model: String? { fields.nonBlankString(19) }
    var label: String? { fields.nonBlankString(21) }

    static func createdAt(_ data: Data) -> Int64? {
        ProtoMessage(data).messages[2].flatMap(positiveTimestamp)
    }

    func generation(createdAt: Int64?, now: Int64)
        -> (tokens: TokenBreakdown, timestamp: Int64?, responseID: String?, refreshAt: Int64?)?
    {
        guard let data = fields.messages[4] else { return nil }
        let usage = ProtoMessage(data)
        guard let tokens = Self.tokenBreakdown(usage.varints) else { return nil }
        let timing = fields.messages[9].map { Self.generationTimestamp($0, createdAt, now) }
        return (tokens, timing?.timestamp, usage.nonBlankString(11).map(rustTrim), timing?.refreshAt)
    }

    static func step(_ data: Data) -> (timestamp: Int64, responseID: String?, index: Int64?)? {
        let fields = ProtoMessage(data)
        guard let timestamp = fields.messages[1].flatMap(positiveTimestamp) else { return nil }
        let responseID = fields.messages[9].flatMap { ProtoMessage($0).nonBlankString(11) }
        let index = fields.messages[20].flatMap { ProtoMessage($0).varints[3] }
            .flatMap { Int64(exactly: $0) }
        return (timestamp, responseID.map(rustTrim), index)
    }

    private static func tokenBreakdown(_ usage: [UInt64: UInt64]) -> TokenBreakdown? {
        // Limit each per-generation counter so corrupt values cannot overflow the
        // collector's totals. The signed 32-bit limit exceeds practical turn sizes.
        guard [2, 3, 4, 5, 9, 10].allSatisfy({ (usage[$0] ?? 0) <= UInt64(Int32.max) }) else {
            return nil
        }
        // Field 1 is a model enum. Field 3 includes both thinking and text.
        let reasoning = Int64(usage[9] ?? 0)
        let text = Int64(usage[10] ?? 0)
        let output = text > 0 ? text : max(0, Int64(usage[3] ?? 0) - reasoning)
        let tokens = TokenBreakdown(
            input: Int64(usage[2] ?? 0), output: output, cacheRead: Int64(usage[5] ?? 0),
            cacheWrite: Int64(usage[4] ?? 0), reasoning: reasoning
        )
        return tokens.total > 0 ? tokens : nil
    }

    private static func positiveTimestamp(_ data: Data) -> Int64? {
        guard let ms = protobufTimestamp(ProtoMessage(data)), ms > 0 else { return nil }
        return ms
    }

    private static func protobufTimestamp(_ fields: ProtoMessage) -> Int64? {
        guard let seconds = fields.varints[1] else { return nil }
        let nanos = fields.varints[2] ?? 0
        guard nanos <= 999_999_999 else { return nil }
        let (milliseconds, multiplicationOverflow) = Int64(bitPattern: seconds)
            .multipliedReportingOverflow(by: 1_000)
        let (timestamp, additionOverflow) = milliseconds.addingReportingOverflow(
            Int64(nanos / 1_000_000))
        return multiplicationOverflow || additionOverflow ? nil : timestamp
    }

    private static let plausibleEpoch = Int64(1_577_836_800_000)...Int64(4_102_444_800_000)
    private static let timestampTolerance: Int64 = 60 * 60 * 1_000

    private static func generationTimestamp(_ data: Data, _ createdAt: Int64?, _ now: Int64)
        -> (timestamp: Int64?, refreshAt: Int64?)
    {
        let fields = ProtoMessage(data)
        if let explicit = fields.messages[4].flatMap(positiveTimestamp) { return (explicit, nil) }
        guard let payload = fields.messages[10], let createdAt, createdAt > 0 else {
            return (nil, nil)
        }
        let earliest = createdAt - timestampTolerance
        let latest = satAdd(now, timestampTolerance)
        var refreshAt: Int64?
        func accepted(_ ms: Int64?) -> Int64? {
            guard let ms, plausibleEpoch.contains(ms), ms >= earliest else { return nil }
            if ms <= latest { return ms }
            // A cache hit must be reconsidered when the clock advances enough
            // to admit a higher-priority timestamp candidate.
            let acceptedAt = ms - timestampTolerance
            refreshAt = min(refreshAt ?? acceptedAt, acceptedAt)
            return nil
        }

        // Some versions stored a timestamp in field 10. Use the session's real
        // creation time to distinguish those timestamps from prompt cache metadata.
        let nested = ProtoMessage(payload)
        // A Timestamp's seconds field is also a valid scalar. Reinterpreting
        // it after rejecting the full timestamp would silently drop nanos
        // and admit the turn before the session window reaches it.
        if let timestamp = protobufTimestamp(nested), plausibleEpoch.contains(timestamp) {
            let value = accepted(timestamp)
            return (value, refreshAt)
        }
        let timestamp = accepted(nested.varints[1].flatMap(epochScalar)?.ms)
            ?? accepted(nested.fixed64s[1].flatMap(epochScalar)?.ms)
            ?? accepted(payload.count == 8 ? rawTimestamp(littleEndianUInt64(payload)) : nil)
        return (timestamp, refreshAt)
    }

    private static func epochScalar(_ raw: UInt64) -> (ms: Int64, unit: Int)? {
        guard let value = Int64(exactly: raw) else { return nil }
        let (secondsAsMs, overflow) = value.multipliedReportingOverflow(by: 1_000)
        let candidates = [overflow ? 0 : secondsAsMs, value, value / 1_000, value / 1_000_000]
        guard let unit = candidates.firstIndex(where: plausibleEpoch.contains) else { return nil }
        return (candidates[unit], unit)
    }

    private static func rawTimestamp(_ raw: UInt64) -> Int64? {
        let littleEndian = epochScalar(raw)
        let bigEndian = epochScalar(raw.byteSwapped)
        guard let littleEndian else { return bigEndian?.ms }
        guard let bigEndian else { return littleEndian.ms }
        // Reversing bytes can turn a shorter little-endian value into an
        // apparently finer-grained date. Reject other disagreements before
        // applying the session window so the outcome stays stable over time.
        if littleEndian.ms == bigEndian.ms || littleEndian.unit < bigEndian.unit {
            return littleEndian.ms
        }
        return nil
    }
}

/// The first occurrence of each field for the protobuf wire types we use.
private struct ProtoMessage {
    private(set) var varints: [UInt64: UInt64] = [:]
    private(set) var fixed64s: [UInt64: UInt64] = [:]
    private(set) var messages: [UInt64: Data] = [:]

    init(_ data: Data) {
        var reader = ProtoReader(data)
        while let tag = reader.varint() {
            let field = tag >> 3
            guard field > 0, field < (1 << 29) else { return }
            switch tag & 7 {
            case 0:
                guard let value = reader.varint() else { return }
                if varints[field] == nil { varints[field] = value }
            case 1:
                guard let bytes = reader.bytes(8) else { return }
                if fixed64s[field] == nil { fixed64s[field] = littleEndianUInt64(bytes) }
            case 2:
                guard let rawLength = reader.varint(), let length = Int(exactly: rawLength),
                    let bytes = reader.bytes(length)
                else { return }
                if messages[field] == nil { messages[field] = bytes }
            case 5:
                guard reader.bytes(4) != nil else { return }
            default:
                return
            }
        }
    }

    func nonBlankString(_ field: UInt64) -> String? {
        guard let bytes = messages[field], let value = String(data: bytes, encoding: .utf8),
            !rustTrim(value).isEmpty
        else { return nil }
        return value
    }
}

private struct ProtoReader {
    private let data: Data
    private var position: Data.Index

    init(_ data: Data) {
        self.data = data
        position = data.startIndex
    }

    mutating func varint() -> UInt64? {
        var value: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard position < data.endIndex else { return nil }
            let byte = data[position]
            position += 1
            guard shift < 63 || byte <= 1 else { return nil }
            value |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return value }
        }
        return nil
    }

    mutating func bytes(_ count: Int) -> Data? {
        guard count <= data.endIndex - position else { return nil }
        let start = position
        position += count
        return data[start..<position]
    }
}

private func littleEndianUInt64(_ data: Data) -> UInt64 {
    UInt64(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
}
