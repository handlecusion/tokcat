import Foundation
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
        let snapshot = try AntigravityQuotaProvider.snapshot(from: Data(cliResponse.utf8), now: now)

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

    @Test func omitsZeroTimestampResetWithoutChangingQuotaOrRealResetTimes() throws {
        let summary = """
            {"groups":[{"name":"Claude and GPT models","buckets":[
              {"window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
              {"window":"5h","remainingFraction":1,"resetTime":"1970-01-01T00:00:00.000Z"},
              {"window":"past","remainingFraction":0.5,"resetTime":"2025-12-12T15:00:00Z"},
              {"window":"future","remaining_fraction":0.25,"reset_time":"2025-12-12T17:00:00Z"}
            ]}]}
            """
        let response = "{\"status\":\"SUCCESS\",\"command\":{\"name\":\"usage\",\"data\":\(summary)}}"
        let result = try AntigravityQuotaProvider.snapshot(from: Data(response.utf8), now: now)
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
                try AntigravityQuotaProvider.snapshot(from: Data(response.utf8), now: now)
            }
        }
    }

    @Test func parsesVersionsTheUsageSubcommandRequires() {
        #expect(AntigravityQuotaProvider.parseCLIVersion("1.5.22\n")?.supportsUsageCommand == true)
        #expect(AntigravityQuotaProvider.parseCLIVersion("v1.5.22")?.supportsUsageCommand == true)
        #expect(AntigravityQuotaProvider.parseCLIVersion("agy_acp_server_1.6.0")?.supportsUsageCommand == true)
        #expect(AntigravityQuotaProvider.parseCLIVersion("1.5.21")?.supportsUsageCommand == false)
        #expect(AntigravityQuotaProvider.parseCLIVersion("1.5.22-rc.1")?.supportsUsageCommand == false)
        #expect(AntigravityQuotaProvider.parseCLIVersion("1.4.99")?.supportsUsageCommand == false)
        #expect(AntigravityQuotaProvider.parseCLIVersion("not-a-version") == nil)
        #expect(AntigravityQuotaProvider.probeTimeout == 30)
    }

    @Test func invokesUsageJsonAfterANewEnoughVersion() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try installAgy(home, script: """
            #!/bin/sh
            printf '%s\\n' "$*" >> agy-invocations
            if [ "$1" = "--version" ]; then
              printf '1.5.22\\n'
              exit 0
            fi
            [ "$1" = "usage" ] && [ "$2" = "--json" ] && [ "$#" -eq 2 ] || exit 2
            /bin/cat <<'JSON'
            \(cliResponse)
            JSON
            """)

        let snapshot = await AntigravityQuotaProvider.fetch(
            environment: ["PATH": "/usr/bin:/bin"], home: home)
        #expect(snapshot.error == nil)
        #expect(snapshot.source == "cli")
        #expect(snapshot.windows.count == 5)
        #expect(invocations(in: home) == ["--version", "usage --json"])
    }

    @Test func doesNotRunUsageWhenTheInstalledCLIIsOlderThan1522() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try installAgy(home, script: """
            #!/bin/sh
            printf '%s\\n' "$*" >> agy-invocations
            if [ "$1" = "--version" ]; then
              printf '1.5.21\\n'
              exit 0
            fi
            printf 'should-not-run\\n'
            exit 0
            """)

        let snapshot = await AntigravityQuotaProvider.fetch(
            environment: ["PATH": "/usr/bin:/bin"], home: home)
        #expect(snapshot.error == AntigravityQuotaProvider.updateMessage)
        #expect(snapshot.windows.isEmpty)
        #expect(invocations(in: home) == ["--version"])
    }

    @Test func stopsWhenTheUsageSubcommandIsRejected() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try installAgy(home, script: """
            #!/bin/sh
            printf '%s\\n' "$*" >> agy-invocations
            if [ "$1" = "--version" ]; then
              printf 'not-a-version\\n'
              exit 0
            fi
            echo 'error: unexpected argument "usage"' >&2
            exit 2
            """)

        let snapshot = await AntigravityQuotaProvider.fetch(
            environment: ["PATH": "/usr/bin:/bin"], home: home)
        #expect(snapshot.error == AntigravityQuotaProvider.updateMessage)
        #expect(snapshot.windows.isEmpty)
        #expect(invocations(in: home) == ["--version", "usage --json"])
    }

    @Test func reportsSignedOutWithoutLaunchingAnotherCommand() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try installAgy(home, script: """
            #!/bin/sh
            printf '%s\\n' "$*" >> agy-invocations
            if [ "$1" = "--version" ]; then
              printf '1.5.28\\n'
              exit 0
            fi
            echo 'Please sign in to view account usage.' >&2
            exit 1
            """)

        let snapshot = await AntigravityQuotaProvider.fetch(
            environment: ["PATH": "/usr/bin:/bin"], home: home)
        #expect(snapshot.error == AntigravityQuotaProvider.signInMessage)
        #expect(snapshot.windows.isEmpty)
        #expect(invocations(in: home) == ["--version", "usage --json"])
    }

    @Test func reportsAMissingCLIWithoutSpawning() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let snapshot = await AntigravityQuotaProvider.fetch(
            environment: ["PATH": "/usr/bin:/bin"], home: home)
        #expect(snapshot.error == AntigravityQuotaProvider.missingCLIMessage)
        #expect(snapshot.source == "cli")
        #expect(snapshot.windows.isEmpty)
        #expect(invocations(in: home).isEmpty)
    }

    @Test func prefersAbsoluteShellPATHAndSkipsDirectoriesAndNonexecutables() throws {
        let files = FileManager.default
        let home = try makeHome()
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
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = ["PATH": "/usr/bin:/bin"]
        for script in [
            "#!/bin/sh\nprintf '%s\\n' \"$*\" >> agy-invocations\nexit 1\n",
            "#!/bin/sh\nprintf 'not json\\n'\n",
        ] {
            try installAgy(home, script: script)
            let failed = await AntigravityQuotaProvider.fetch(environment: environment, home: home)
            #expect(failed.clientId == "antigravity")
            #expect(failed.source == "cli")
            #expect(failed.error != nil)
            #expect(failed.windows.isEmpty)
        }
        try installAgy(home, script: """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              printf '1.5.22\\n'
              exit 0
            fi
            /bin/cat <<'JSON'
            \(cliResponse)
            JSON
            """)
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

    @Test func capturedOutputKeepsStderrOnANonZeroExit() {
        let result = capturedOutputWithTimeout(
            "/bin/sh", ["-c", "printf 'out\\n'; printf 'err\\n' >&2; exit 3"], timeout: 5)
        guard case .success(.failed(let stdout, let stderr)) = result else {
            Issue.record("Expected a failed run with both pipes, got \(result)")
            return
        }
        #expect(String(decoding: stdout, as: UTF8.self) == "out\n")
        #expect(String(decoding: stderr, as: UTF8.self) == "err\n")
    }

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokcat-agy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func installAgy(_ home: URL, script: String) throws {
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let agy = bin.appendingPathComponent("agy")
        try Data(script.utf8).write(to: agy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agy.path)
    }

    private func invocations(in home: URL) -> [String] {
        let url = home.appendingPathComponent("agy-invocations")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }
}
