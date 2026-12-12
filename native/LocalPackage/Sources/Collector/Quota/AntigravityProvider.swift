import DataSource
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum AntigravityQuotaProvider {
    private static let responseLimit = 1024 * 1024
    private static let loopbackTimeout: TimeInterval = 5

    enum Source: String {
        case cli
        case languageServer = "language-server"
    }

    public static var isConfigured: Bool {
        let environment = ProcessInfo.processInfo.environment
        return loopbackRequest(environment: environment) != nil
            || cliExecutable(environment: environment, home: FileManager.default.homeDirectoryForCurrentUser) != nil
    }

    public static func fetch() async -> AgentUsageSnapshot {
        await fetch(
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func fetch(environment: [String: String], home: URL) async -> AgentUsageSnapshot {
        let executable = cliExecutable(environment: environment, home: home)
        if let request = loopbackRequest(environment: environment) {
            do {
                let data = try await loopbackQuota(request)
                return try snapshot(from: data, source: .languageServer, now: Date())
            } catch {
                if executable == nil { return failure(error, source: .languageServer) }
            }
        }

        guard let executable else {
            return failure(QuotaError("Install the Antigravity CLI to read your quota."), source: .cli)
        }
        do {
            let data = try await cliQuota(executable, home: home)
            return try snapshot(from: data, source: .cli, now: Date())
        } catch {
            return failure(error, source: .cli)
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

    private static func cliQuota(_ executable: String, home: URL) async throws -> Data {
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: outputWithTimeout(
                    executable, ["-p", "/usage", "--output-format", "json", "--log-file", "/dev/null"],
                    timeout: 10, maximumOutputBytes: responseLimit, currentDirectory: home))
            }
        }
        switch result {
        case .success(.ok(let data)):
            return data
        case .success(.timedOut):
            throw QuotaError("Antigravity quota command timed out.")
        case .success(.failed):
            throw QuotaError("Antigravity quota command failed. Open agy and check your sign-in.")
        case .failure(let error):
            throw QuotaError("Antigravity quota command failed. \(error)")
        }
    }

    static func loopbackRequest(environment: [String: String]) -> URLRequest? {
        let address = environment["ANTIGRAVITY_LS_ADDRESS"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitPort = environment["ANTIGRAVITY_LS_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = address.flatMap(loopbackAddress)
            ?? explicitPort.flatMap { loopbackAddress("127.0.0.1:\($0)") }
        guard var base else { return nil }
        base.path = "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
        guard let url = base.url else { return nil }

        var request = URLRequest(url: url, timeoutInterval: loopbackTimeout)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        if let token = environment["ANTIGRAVITY_CSRF_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty,
           token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) {
            request.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        }
        return request
    }

    private static func loopbackAddress(_ address: String) -> URLComponents? {
        let value = address.contains("://") ? address : "http://\(address)"
        guard var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host?.lowercased(),
              let port = components.port, (1...65_535).contains(port),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/" else { return nil }

        components.scheme = scheme
        switch host {
        case "localhost", "127.0.0.1": components.host = "127.0.0.1"
        case "[::1]", "::1": components.host = "[::1]"
        default: return nil
        }
        return components
    }

    private static func loopbackQuota(_ request: URLRequest) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = loopbackTimeout
        configuration.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false]
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let reply = try await withCheckedThrowingContinuation { continuation in
            let delegate = AntigravityLoopbackReply(limit: responseLimit, continuation: continuation)
            let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            session.dataTask(with: request).resume()
        }
        switch reply.status {
        case 200..<300:
            return reply.body
        case 401, 403:
            throw QuotaError("Antigravity language server denied access. Check ANTIGRAVITY_CSRF_TOKEN or sign in with agy.")
        default:
            throw QuotaError("Antigravity language server returned HTTP \(reply.status).")
        }
    }

    static func snapshot(from data: Data, source: Source, now: Date) throws -> AgentUsageSnapshot {
        guard let payload = JSONValue.parse(data) else {
            throw QuotaError("Antigravity quota returned invalid JSON.")
        }
        let summary: JSONValue?
        switch source {
        case .cli:
            guard payload["status"]?.asString == "SUCCESS",
                  payload["command"]?["name"]?.asString == "usage" else {
                throw QuotaError("Antigravity quota is unavailable. Open agy and check your sign-in.")
            }
            summary = payload["command"]?["data"]
        case .languageServer:
            summary = payload["response"]
        }
        guard let summary, summary.asObject != nil else {
            throw QuotaError("Antigravity quota response is missing its summary.")
        }
        guard let groups = summary["groups"]?.asArray, !groups.isEmpty else {
            throw QuotaError("Antigravity returned no model quotas. Open agy and check your sign-in.")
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
                    // Antigravity can return a zero timestamp for a reset.
                    // Do not describe that placeholder as "Resets now".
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
            clientId: "antigravity", source: source.rawValue,
            updatedAt: QuotaDates.rfc3339Millis(now), windows: windows)
    }

    private static func failure(_ error: any Error, source: Source) -> AgentUsageSnapshot {
        AgentUsageSnapshot(
            clientId: "antigravity", source: source.rawValue,
            updatedAt: QuotaDates.rfc3339Millis(Date()), error: "\(error)")
    }
}

// URLSession serializes callbacks on its delegate queue. Keep the local reply
// bounded and decline redirects so the session header stays on loopback.
private final class AntigravityLoopbackReply: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Response = (status: Int, body: Data)

    private let limit: Int
    private let continuation: CheckedContinuation<Response, any Error>
    private var body = Data()
    private var tooLarge = false

    init(limit: Int, continuation: CheckedContinuation<Response, any Error>) {
        self.limit = limit
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !tooLarge else { return }
        if data.count > limit - body.count {
            tooLarge = true
            dataTask.cancel()
        } else {
            body.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        defer { session.finishTasksAndInvalidate() }
        if tooLarge {
            continuation.resume(throwing: QuotaError("Antigravity language server response is too large."))
        } else if let error = error as? URLError, error.code == .timedOut {
            continuation.resume(throwing: QuotaError("Antigravity language server timed out."))
        } else if error == nil, let response = task.response as? HTTPURLResponse {
            continuation.resume(returning: (response.statusCode, body))
        } else {
            continuation.resume(throwing: QuotaError("Antigravity language server is unavailable."))
        }
    }
}
