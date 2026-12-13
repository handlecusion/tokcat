import DataSource
import Foundation

// Antigravity account limits. Local token history is a separate, read-only
// SQLite scan and does not come through here.
//
// Quota reads follow the official scripting command, `agy usage --json`,
// which ships in the CLI at 1.5.22. That command contacts Google. There is
// no `-p /usage` fallback and no local language-server call: both were
// alternate ways to pull the same account quota, and Google has suspended
// accounts over third-party tools that run the CLI to read usage. An older
// binary that rejects `usage`, or a binary older than 1.5.22, stops here.
public enum AntigravityQuotaProvider {
    /// Whole probe, version check included. One in-flight read is killed
    /// here rather than left attached to a signed-in account.
    static let probeTimeout: TimeInterval = 30
    private static let responseLimit = 1024 * 1024
    /// First release that documents `agy usage`.
    static let minimumUsageVersion = CLIVersion(major: 1, minor: 5, patch: 22, isPrerelease: false)

    static let updateMessage = "Update Antigravity to 1.5.22 or newer to see limits."
    static let signInMessage = "Sign in with Google to see Antigravity limits."
    static let missingCLIMessage = "Install the Antigravity CLI to see limits."
    static let failedMessage = "Could not read Antigravity limits."

    struct CLIVersion: Equatable {
        var major: Int
        var minor: Int
        var patch: Int
        var isPrerelease: Bool

        /// `agy usage` exists from 1.5.22. A prerelease of that version
        /// (1.5.22-rc.1) is older than the release that added the subcommand.
        var supportsUsageCommand: Bool {
            let floor = AntigravityQuotaProvider.minimumUsageVersion
            if major != floor.major { return major > floor.major }
            if minor != floor.minor { return minor > floor.minor }
            if patch != floor.patch { return patch > floor.patch }
            return !isPrerelease
        }
    }

    public static var isConfigured: Bool {
        cliExecutable(
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser) != nil
    }

    public static func fetch() async -> AgentUsageSnapshot {
        await fetch(
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func fetch(environment: [String: String], home: URL) async -> AgentUsageSnapshot {
        guard let executable = cliExecutable(environment: environment, home: home) else {
            return failure(QuotaError(missingCLIMessage))
        }
        do {
            let data = try await cliQuota(executable, home: home)
            return try snapshot(from: data, now: Date())
        } catch {
            return failure(error)
        }
    }

    static func cliExecutable(environment: [String: String], home: URL) -> String? {
        let shellDirectories = (environment["PATH"] ?? "").split(separator: ":")
            .filter { $0.hasPrefix("/") }
            .map(String.init)
        // Finder launches do not inherit the shell's PATH. The official
        // installer puts agy in ~/.local/bin on macOS.
        let directories = shellDirectories + [
            home.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        let files = FileManager.default
        for directory in directories {
            let path = URL(fileURLWithPath: directory).appendingPathComponent("agy").path
            var isDirectory = ObjCBool(false)
            if files.fileExists(atPath: path, isDirectory: &isDirectory),
               !isDirectory.boolValue, files.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// `agy --version`, then `agy usage --json` only when that version is
    /// new enough or could not be parsed. A rejected subcommand is the
    /// signal for an unversioned old binary. Nothing else is spawned.
    private static func cliQuota(_ executable: String, home: URL) async throws -> Data {
        let deadline = Date().addingTimeInterval(probeTimeout)
        let version = try await run(executable, ["--version"], deadline: deadline, home: home)
        if let parsed = parseCLIVersion(version.text), !parsed.supportsUsageCommand {
            throw QuotaError(updateMessage)
        }
        let usage = try await run(executable, ["usage", "--json"], deadline: deadline, home: home)
        if isUsageSubcommandRejected(usage.text) {
            throw QuotaError(updateMessage)
        }
        if isSignInPrompt(usage.text) {
            throw QuotaError(signInMessage)
        }
        guard usage.ok else {
            throw QuotaError(failedMessage)
        }
        return usage.stdout
    }

    private struct CLIResult {
        var stdout: Data
        var stderr: Data
        var ok: Bool

        var text: String {
            let out = String(decoding: stdout, as: UTF8.self)
            let err = String(decoding: stderr, as: UTF8.self)
            return out + "\n" + err
        }
    }

    private static func run(
        _ executable: String, _ arguments: [String], deadline: Date, home: URL
    ) async throws -> CLIResult {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            throw QuotaError("Antigravity quota command timed out.")
        }
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: capturedOutputWithTimeout(
                    executable, arguments,
                    timeout: remaining,
                    maximumOutputBytes: responseLimit,
                    currentDirectory: home))
            }
        }
        switch result {
        case .success(.ok(let output)):
            return CLIResult(stdout: output.stdout, stderr: output.stderr, ok: true)
        case .success(.failed(let stdout, let stderr)):
            return CLIResult(stdout: stdout, stderr: stderr, ok: false)
        case .success(.timedOut):
            throw QuotaError("Antigravity quota command timed out.")
        case .failure(let error):
            throw QuotaError("Antigravity quota command failed. \(error.message)")
        }
    }

    /// First semver in `agy --version` output. The CLI prints the number
    /// alone (`1.5.22`); a `v` or `agy_acp_server_` prefix is accepted too.
    static func parseCLIVersion(_ output: String) -> CLIVersion? {
        for lineSub in output.split(whereSeparator: \.isNewline) {
            let line = lineSub.trimmingCharacters(in: .whitespaces)
            if let version = parseCLIVersionLine(line) { return version }
        }
        return nil
    }

    private static func parseCLIVersionLine(_ line: String) -> CLIVersion? {
        var rest = line
        let prefixes = ["agy_acp_server_", "v", "agy ", "antigravity "]
        for prefix in prefixes where rest.hasPrefix(prefix) {
            rest.removeFirst(prefix.count)
            break
        }
        rest = rest.trimmingCharacters(in: .whitespaces)
        guard let start = rest.firstIndex(where: \.isNumber) else { return nil }
        // Only accept a version that occupies the line, so a sentence that
        // merely mentions a version is not treated as `agy --version`.
        if start != rest.startIndex { return nil }
        let body = rest[start...]
        let parts = body.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = Int(parts[0]),
              let minor = Int(parts[1])
        else { return nil }
        let patchPart = parts[2]
        let patchDigits = patchPart.prefix(while: \.isNumber)
        guard !patchDigits.isEmpty, let patch = Int(patchDigits) else { return nil }
        let suffix = patchPart.dropFirst(patchDigits.count)
        let prerelease = suffix.first == "-"
        if !suffix.isEmpty && !prerelease { return nil }
        return CLIVersion(major: major, minor: minor, patch: patch, isPrerelease: prerelease)
    }

    private static func isUsageSubcommandRejected(_ text: String) -> Bool {
        text.range(of: "unexpected argument \"usage\"", options: .caseInsensitive) != nil
            || text.range(of: "unexpected argument 'usage'", options: .caseInsensitive) != nil
    }

    /// A signed-out CLI prints this and exits. Do not answer it by spawning
    /// a login flow or opening a browser.
    private static func isSignInPrompt(_ text: String) -> Bool {
        text.range(of: "please sign in", options: .caseInsensitive) != nil
    }

    static func snapshot(from data: Data, now: Date) throws -> AgentUsageSnapshot {
        guard let payload = JSONValue.parse(data) else {
            throw QuotaError("Antigravity quota returned invalid JSON.")
        }
        guard payload["status"]?.asString == "SUCCESS",
              payload["command"]?["name"]?.asString == "usage" else {
            throw QuotaError(failedMessage)
        }
        guard let summary = payload["command"]?["data"], summary.asObject != nil else {
            throw QuotaError("Antigravity quota response is missing its summary.")
        }
        guard let groups = summary["groups"]?.asArray, !groups.isEmpty else {
            throw QuotaError("Antigravity returned no model quotas.")
        }

        var labels: Set<String> = []
        var suffixes: [String: Int] = [:]
        var windows: [UsageWindow] = []
        for (index, group) in groups.enumerated() {
            let name = firstNonEmpty([group["displayName"]?.asString, group["name"]?.asString])
                ?? "Model group \(index + 1)"
            let groupLabel = switch name.lowercased() {
            case "gemini models": "Gemini"
            case "claude and gpt models": "Claude & GPT"
            default: name
            }
            for bucket in group["buckets"]?.asArray ?? [] {
                guard let remaining = bucket["remainingFraction"]?.asDouble
                    ?? bucket["remaining_fraction"]?.asDouble, remaining.isFinite else { continue }
                let name = firstNonEmpty([
                    bucket["window"]?.asString, bucket["displayName"]?.asString, bucket["name"]?.asString,
                ]) ?? "Limit"
                let windowLabel = switch name.lowercased() {
                case "weekly", "weekly limit remaining": "Weekly"
                case "5h", "five hour limit remaining", "five-hour limit remaining": "5h"
                default: name
                }
                let baseLabel = "\(groupLabel) · \(windowLabel)"
                var label = baseLabel
                while !labels.insert(label).inserted {
                    let suffix = suffixes[baseLabel, default: 2]
                    label = "\(baseLabel) (\(suffix))"
                    suffixes[baseLabel] = suffix + 1
                }
                let percent = min(1.0, max(0.0, remaining)) * 100.0
                let reset = (bucket["resetTime"]?.asString ?? bucket["reset_time"]?.asString)
                    .flatMap(QuotaDates.parse)
                    // An untouched bucket reports the Unix epoch. That is not
                    // a reset time, and it must not read as "Resets now".
                    .flatMap { $0.timeIntervalSince1970 == 0 ? nil : $0 }
                windows.append(UsageWindow(
                    label: label, usedPercent: 100.0 - percent, remainingPercent: percent,
                    resetsAt: reset.map(QuotaDates.rfc3339Millis),
                    resetText: reset.map { quotaResetText(reset: $0, now: now) }))
            }
        }
        guard !windows.isEmpty else {
            throw QuotaError("Antigravity returned no usable quota windows.")
        }
        return AgentUsageSnapshot(
            clientId: "antigravity", source: "cli",
            updatedAt: QuotaDates.rfc3339Millis(now), windows: windows)
    }

    private static func failure(_ error: any Error) -> AgentUsageSnapshot {
        AgentUsageSnapshot(
            clientId: "antigravity", source: "cli",
            updatedAt: QuotaDates.rfc3339Millis(Date()), error: "\(error)")
    }
}
