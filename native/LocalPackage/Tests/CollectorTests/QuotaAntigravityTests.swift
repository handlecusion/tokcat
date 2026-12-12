import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

@testable import Collector

@Suite struct QuotaAntigravityTests {
    private let now = Date(timeIntervalSince1970: 1_765_555_200)
    private let summary = """
        {
          "groups": [
            {"displayName":"Gemini Models","buckets":[
              {"window":"5h","remainingFraction":0.25,"resetTime":"2025-12-12T17:00:00Z"},
              {"window":"weekly","remainingFraction":1},
              {"window":"ignored","resetTime":"2025-12-19T16:00:00Z"}
            ]},
            {"name":"Claude and GPT models","buckets":[
              {"name":"Weekly Limit Remaining","remaining_fraction":0.5,"reset_time":"2025-12-19T16:00:00.125Z"},
              {"window":"5h","remainingFraction":-0.1},
              {"window":"5h","remainingFraction":1.1}
            ]}
          ]
        }
        """

    private var cliResponse: String {
        """
        {"status":"SUCCESS","command":{"name":"usage","data":\(summary)}}
        """
    }

    @Test func mapsEachGroupAndBucketFromStructuredCLIOutput() throws {
        let snapshot = try AntigravityQuotaProvider.snapshot(
            from: Data(cliResponse.utf8), source: .cli, now: now)

        #expect(snapshot.clientId == "antigravity")
        #expect(snapshot.source == "cli")
        #expect(snapshot.windows.map(\.label) == [
            "Gemini · 5h", "Gemini · Weekly", "Claude & GPT · Weekly",
            "Claude & GPT · 5h", "Claude & GPT · 5h (2)",
        ])
        #expect(snapshot.windows.map(\.usedPercent) == [75, 0, 50, 100, 0])
        #expect(snapshot.windows.map(\.remainingPercent) == [25, 100, 50, 0, 100])
        #expect(snapshot.windows[0].resetsAt == "2025-12-12T17:00:00.000Z")
        #expect(snapshot.windows[0].resetText == "Resets in 1h")
        #expect(snapshot.windows[1].resetText == nil)
        #expect(snapshot.windows[2].resetsAt == "2025-12-19T16:00:00.125Z")
    }

    @Test func mapsSameWindowsFromConnectRPCEnvelope() throws {
        let cli = try AntigravityQuotaProvider.snapshot(
            from: Data(cliResponse.utf8), source: .cli, now: now)
        let rpc = try AntigravityQuotaProvider.snapshot(
            from: Data("{\"response\":\(summary)}".utf8), source: .languageServer, now: now)

        #expect(rpc.source == "language-server")
        #expect(rpc.windows == cli.windows)
    }

    @Test func omitsZeroTimestampResetWithoutChangingQuotaOrRealResetTimes() throws {
        let summary = """
            {"groups":[{"name":"Claude and GPT models","buckets":[
              {"window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
              {"window":"5h","remainingFraction":1,"resetTime":"1970-01-01T00:00:00.000Z"},
              {"window":"past","remainingFraction":0.5,"resetTime":"2025-12-12T15:00:00Z"},
              {"window":"future","remaining_fraction":0.25,"reset_time":"2025-12-12T17:00:00Z"}
            ]}]}
            """
        for source in [AntigravityQuotaProvider.Source.cli, .languageServer] {
            let response = source == .cli
                ? "{\"status\":\"SUCCESS\",\"command\":{\"name\":\"usage\",\"data\":\(summary)}}"
                : "{\"response\":\(summary)}"
            let result = try AntigravityQuotaProvider.snapshot(from: Data(response.utf8), source: source, now: now)
            #expect(result.windows.map(\.remainingPercent) == [100, 100, 50, 25])
            #expect(result.windows[0].resetsAt == nil)
            #expect(result.windows[0].resetText == nil)
            #expect(result.windows[1].resetsAt == nil)
            #expect(result.windows[1].resetText == nil)
            #expect(result.windows[2].resetsAt == "2025-12-12T15:00:00.000Z")
            #expect(result.windows[2].resetText == "Resets now")
            #expect(result.windows[3].resetsAt == "2025-12-12T17:00:00.000Z")
            #expect(result.windows[3].resetText == "Resets in 1h")
        }
    }

    @Test func rejectsUnsuccessfulAndEmptyQuotaResponses() {
        for response in [
            "not json",
            "{\"status\":\"ERROR\",\"command\":{\"name\":\"usage\",\"data\":\(summary)}}",
            "{\"status\":\"SUCCESS\",\"command\":{\"name\":\"model\",\"data\":\(summary)}}",
            "{\"status\":\"SUCCESS\",\"command\":{\"name\":\"usage\",\"data\":{\"groups\":[]}}}",
            """
            {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
              {"buckets":[{"window":"weekly"}]}
            ]}}}
            """,
        ] {
            #expect(throws: QuotaError.self) {
                try AntigravityQuotaProvider.snapshot(from: Data(response.utf8), source: .cli, now: now)
            }
        }
    }

    @Test func usesExplicitLoopbackAddressAndConnectHeaders() throws {
        let request = try #require(AntigravityQuotaProvider.loopbackRequest(environment: [
            "ANTIGRAVITY_LS_ADDRESS": "localhost:45015",
            "ANTIGRAVITY_LS_PORT": "45016",
            "ANTIGRAVITY_CSRF_TOKEN": "sample-token",
        ]))
        #expect(request.url?.absoluteString == "http://127.0.0.1:45015/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary")
        #expect(request.httpMethod == "POST")
        #expect(request.httpBody == Data("{}".utf8))
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Connect-Protocol-Version") == "1")
        #expect(request.value(forHTTPHeaderField: "X-Codeium-Csrf-Token") == "sample-token")
    }

    @Test func rejectsNonLoopbackAndCredentialOrPathComponents() throws {
        for address in [
            "https://remote.example:45015", "http://127.0.0.1.remote.example:45015",
            "http://127.0.0.1:45015@remote.example:45016", "http://user@127.0.0.1:45015",
            "http://127.0.0.1:45015/path", "http://127.0.0.1:45015?x=y",
            "ftp://127.0.0.1:45015", "http://127.0.0.1:65536",
        ] {
            #expect(AntigravityQuotaProvider.loopbackRequest(environment: ["ANTIGRAVITY_LS_ADDRESS": address]) == nil)
        }
        let request = try #require(AntigravityQuotaProvider.loopbackRequest(environment: [
            "ANTIGRAVITY_LS_ADDRESS": "http://remote.example:45015",
            "ANTIGRAVITY_LS_PORT": "45016",
            "ANTIGRAVITY_CSRF_TOKEN": "bad\r\nheader",
        ]))
        #expect(request.url?.port == 45016)
        #expect(request.url?.host == "127.0.0.1")
        #expect(request.value(forHTTPHeaderField: "X-Codeium-Csrf-Token") == nil)
    }

    @Test func invokesTheOfficialInstallPathWithoutShellPATH() async throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bin = home.appendingPathComponent(".local/bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }

        let agy = bin.appendingPathComponent("agy")
        let script = """
            #!/bin/sh
            [ "$#" -eq 6 ] && [ "$1" = "-p" ] && [ "$2" = "/usage" ] &&
              [ "$3" = "--output-format" ] && [ "$4" = "json" ] &&
              [ "$5" = "--log-file" ] && [ "$6" = "/dev/null" ] || exit 2
            /bin/cat <<'JSON'
            \(cliResponse)
            JSON
            """
        try Data(script.utf8).write(to: agy)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)

        let snapshot = await AntigravityQuotaProvider.fetch(environment: ["PATH": "/usr/bin:/bin"], home: home)
        #expect(snapshot.error == nil)
        #expect(snapshot.source == "cli")
        #expect(snapshot.windows.count == 5)
    }

    @Test func prefersAbsoluteShellPATHAndSkipsDirectoriesAndNonexecutables() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        let directories = ["directory", "nonexecutable", "preferred", ".local/bin"]
            .map { home.appendingPathComponent($0) }
        for directory in directories {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try files.createDirectory(at: directories[0].appendingPathComponent("agy"), withIntermediateDirectories: true)
        for index in 1...3 {
            let path = directories[index].appendingPathComponent("agy")
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: path)
            try files.setAttributes([.posixPermissions: index == 1 ? 0o644 : 0o755], ofItemAtPath: path.path)
        }
        let environment = ["PATH": "relative:" + directories.prefix(3).map(\.path).joined(separator: ":")]
        #expect(AntigravityQuotaProvider.cliExecutable(environment: environment, home: home)
            == directories[2].appendingPathComponent("agy").path)
    }

    @Test func retriesFailedOrMalformedCLIOnTheNextFetch() async throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bin = home.appendingPathComponent(".local/bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }
        let agy = bin.appendingPathComponent("agy")
        let environment = ["PATH": "/usr/bin:/bin"]
        for script in ["#!/bin/sh\nexit 1\n", "#!/bin/sh\nprintf 'not json'\n"] {
            try Data(script.utf8).write(to: agy)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
            let failed = await AntigravityQuotaProvider.fetch(environment: environment, home: home)
            #expect(failed.clientId == "antigravity")
            #expect(failed.source == "cli")
            #expect(failed.error != nil)
            #expect(failed.windows.isEmpty)
        }
        let success = "#!/bin/sh\n/bin/cat <<'JSON'\n\(cliResponse)\nJSON\n"
        try Data(success.utf8).write(to: agy)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
        let recovered = await AntigravityQuotaProvider.fetch(environment: environment, home: home)
        #expect(recovered.error == nil)
        #expect(recovered.windows.count == 5)
    }

    @Test func capsSubprocessOutput() {
        let result = outputWithTimeout("/bin/sh", ["-c", "printf abcde"], timeout: 5, maximumOutputBytes: 4)
        guard case .failure(let error) = result else {
            Issue.record("Expected the output limit to reject the response.")
            return
        }
        #expect(error.message == "Command output is too large.")
    }
}
