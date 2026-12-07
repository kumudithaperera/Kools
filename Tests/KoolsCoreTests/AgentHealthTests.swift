@testable import KoolsCore
import XCTest

/// Every name, URL and token here is invented.
final class MCPParserTests: XCTestCase {
    private func parse(_ stdout: String, exit: Int32 = 0, timedOut: Bool = false, stderr: String = "") -> MCPCheck {
        AgentHealth.parseMCP(AgentCommandResult(exitCode: exit, stdout: stdout, stderr: stderr, timedOut: timedOut))
    }

    private let sample = """
    Checking MCP server health…

    alpha: https://mcp.example.invalid/sse?userToken=FAKE-TOKEN-123 (SSE) - ✔ Connected
    plugin:demo:tools: npx -y demo-mcp - ✔ Connected
    claude.ai Demo Server: https://example.invalid/mcp - ! Needs authentication
    beta: node /opt/beta/server.js - ✘ Failed to connect
    """

    func testParsesNamesAndStates() {
        XCTAssertEqual(parse(sample), .servers([
            MCPServer(name: "alpha", state: .connected),
            MCPServer(name: "plugin:demo:tools", state: .connected),
            MCPServer(name: "claude.ai Demo Server", state: .needsSignIn),
            MCPServer(name: "beta", state: .down),
        ]))
    }

    func testEveryGlyphMapsToItsState() {
        let output = """
        a: cmd - ✔ Connected
        b: cmd - ✘ Failed
        c: cmd - ! Needs authentication
        d: cmd - ⏸ Paused
        e: cmd - ⊘ Disabled
        """
        XCTAssertEqual(parse(output), .servers([
            MCPServer(name: "a", state: .connected),
            MCPServer(name: "b", state: .down),
            MCPServer(name: "c", state: .needsSignIn),
            MCPServer(name: "d", state: .other),
            MCPServer(name: "e", state: .other),
        ]))
    }

    func testLastStatusWinsWhenTextContainsDashes() {
        // A command argument that looks like a status comes before the real one.
        let arg = "beta: node server.js - ✔ - ✘ Failed to connect"
        XCTAssertEqual(parse(arg), .servers([MCPServer(name: "beta", state: .down)]))
        // Dashes in the error text that aren't followed by a glyph don't count.
        let error = "beta: node server.js - ✘ Failed to connect — spawn error - a - b"
        XCTAssertEqual(parse(error), .servers([MCPServer(name: "beta", state: .down)]))
    }

    func testNameIsTextBeforeFirstColonSpace() {
        let output = "plugin:x:y: node a: b - ✔ Connected"
        XCTAssertEqual(parse(output), .servers([MCPServer(name: "plugin:x:y", state: .connected)]))
    }

    func testUnknownStatusIsNeverConnected() {
        let output = """
        a: cmd - ✔ Connected
        b: cmd - ★ Brand new status
        c: cmd - ⚠ Connected
        """
        // Inside a server list, a line with an unknown status is kept as `.other`, not dropped.
        XCTAssertEqual(parse(output), .servers([
            MCPServer(name: "a", state: .connected),
            MCPServer(name: "b", state: .other),
            MCPServer(name: "c", state: .other),
        ]))
        // On its own it doesn't prove the output is a server list.
        XCTAssertEqual(parse("b: cmd - ★ Brand new status"), .unreadable(.unrecognised))
    }

    func testWarningMarkIsSignInOnlyWhenTheTextSaysAuthentication() {
        let output = """
        a: cmd - ! Needs authentication
        b: cmd - ! Connected · tools fetch failed
        c: cmd - ⚠ Not configured
        """
        XCTAssertEqual(parse(output), .servers([
            MCPServer(name: "a", state: .needsSignIn),
            MCPServer(name: "b", state: .other),
            MCPServer(name: "c", state: .other),
        ]))
    }

    func testProseAndPathLinesWithADashNeverBecomeServers() {
        let output = """
        a: cmd - ✔ Connected
        Location: /Users/x/Backup - old/.claude.json
        Tip: use X - for Y
        a: cmd - ✔ Connected
        """
        XCTAssertEqual(parse(output), .servers([MCPServer(name: "a", state: .connected)]), "also listed once")
    }

    func testRcNoiseAndWarningsAreIgnored() {
        let output = """
        Welcome back!
        Warning: Found invalid settings in /tmp/x.json: unknown key
        Checking MCP server health…
        alpha: cmd - ✔ Connected
        """
        let check = parse(output)
        guard case .servers(let servers) = check else { return XCTFail("\(check)") }
        XCTAssertEqual(servers.filter { $0.name == "alpha" }.count, 1)
        XCTAssertFalse(servers.contains { $0.name.hasPrefix("Warning") || $0.name == "Welcome back!" })
    }

    func testNoServersMessageIsNotAnError() {
        XCTAssertEqual(parse("No MCP servers configured. Use `claude mcp add` to add a server.\n"), .noServers)
    }

    func testEmptyAndGarbageOutputIsUnreadableNeverFine() {
        XCTAssertEqual(parse(""), .unreadable(.unrecognised))
        XCTAssertEqual(parse("something went sideways\nat line 3\n"), .unreadable(.unrecognised))
        XCTAssertEqual(parse("\u{1B}[31m???\u{0}\u{1}"), .unreadable(.unrecognised))
    }

    func testTimeoutAndFailureAreUnreadable() {
        XCTAssertEqual(parse(sample, timedOut: true), .unreadable(.timedOut))
        XCTAssertEqual(parse(sample, exit: 1), .unreadable(.failed))
    }

    func testMissingToolIsNotInstalled() {
        XCTAssertEqual(parse("", exit: 127), .notInstalled)
        XCTAssertEqual(parse("zsh: command not found: claude", exit: 127, stderr: "x"), .notInstalled)
    }

    func testTokensAndUrlsNeverReachTheResult() {
        let check = parse(sample, stderr: "userToken=FAKE-TOKEN-123")
        XCTAssertFalse("\(check)".contains("FAKE-TOKEN"))
        XCTAssertFalse("\(check)".contains("example.invalid"))
        let failed = parse("alpha: https://x.invalid/?userToken=FAKE-TOKEN-123 - ✘ Failed", exit: 1,
                           stderr: "userToken=FAKE-TOKEN-123")
        XCTAssertFalse("\(failed)".contains("FAKE-TOKEN"))
        XCTAssertFalse("\(parse("garbage userToken=FAKE-TOKEN-123"))".contains("FAKE-TOKEN"))
    }

    func testReasonsAreFixedShortText() {
        XCTAssertEqual(UnreadableReason.timedOut.message, "It took too long")
        XCTAssertEqual(UnreadableReason.failed.message, "The command failed")
        XCTAssertEqual(UnreadableReason.unrecognised.message, "The output wasn't recognised")
    }
}

final class SyncParserTests: XCTestCase {
    private func parse(_ stdout: String, stderr: String = "", exit: Int32 = 0, timedOut: Bool = false) -> SyncCheck {
        AgentHealth.parseSync(AgentCommandResult(exitCode: exit, stdout: stdout, stderr: stderr, timedOut: timedOut))
    }

    func testInSync() {
        XCTAssertEqual(parse("in sync\n"), .inSync(warnings: []))
    }

    func testInSyncWithWarnings() {
        XCTAssertEqual(
            parse("in sync\n", stderr: "warning: demo secret missing\nwarning: second\n"),
            .inSync(warnings: ["demo secret missing", "second"])
        )
    }

    func testPendingChanges() {
        let out = "would write /Users/x/.config/demo/config.toml\nwould relink /Users/x/.claude/rules\n"
        XCTAssertEqual(parse(out, stderr: "warning: w1\n"), .drift(
            pending: ["would write /Users/x/.config/demo/config.toml", "would relink /Users/x/.claude/rules"],
            warnings: ["w1"]
        ))
    }

    func testPendingBeatsInSyncLine() {
        XCTAssertEqual(parse("would link a -> b\nin sync\n"), .drift(pending: ["would link a -> b"], warnings: []))
    }

    func testNonZeroExitIsNeverInSync() {
        XCTAssertEqual(parse("in sync\n", exit: 1), .unreadable(.failed))
        XCTAssertEqual(parse("would write x\n", stderr: "Traceback…", exit: 1), .unreadable(.failed))
    }

    func testTimeoutIsNeverInSync() {
        XCTAssertEqual(parse("in sync\n", timedOut: true), .unreadable(.timedOut))
    }

    func testNoRecognisedLinesIsUnreadable() {
        XCTAssertEqual(parse(""), .unreadable(.unrecognised))
        XCTAssertEqual(parse("Welcome back!\nloaded rc\n", stderr: "warning: w"), .unreadable(.unrecognised))
    }

    func testRcNoiseIsIgnored() {
        XCTAssertEqual(parse("Welcome back!\nin sync\nBye\n"), .inSync(warnings: []))
        XCTAssertEqual(parse("Hi\nwould write f\n"), .drift(pending: ["would write f"], warnings: []))
        // "in sync" must be a whole line, not a substring of other text.
        XCTAssertEqual(parse("not in sync with the world\n"), .unreadable(.unrecognised))
    }

    func testMissingToolIsNotInstalled() {
        XCTAssertEqual(parse("", exit: 127), .notInstalled)
    }

    func testLongLinesAndLongListsAreCapped() {
        let long = "would write " + String(repeating: "x", count: 1000)
        guard case .drift(let pending, _) = parse(long) else { return XCTFail() }
        XCTAssertLessThanOrEqual(pending[0].count, 200)
        let many = (1...100).map { "would write f\($0)" }.joined(separator: "\n")
        guard case .drift(let capped, _) = parse(many) else { return XCTFail() }
        XCTAssertEqual(capped.count, 20)
    }
}

final class IgnoredServersTests: XCTestCase {
    private func servers(_ pairs: (String, MCPState)...) -> [MCPServer] {
        pairs.map { MCPServer(name: $0.0, state: $0.1) }
    }

    func testIgnoredDownServerLeavesTheProblemListAndDot() {
        let results = servers(("alpha", .down), ("beta", .connected))
        let check = MCPCheck.servers(results)
        XCTAssertEqual(AgentHealth.badge(mcp: check, sync: nil, ignoring: IgnoredServers()), .warning)

        var ignored = IgnoredServers()
        ignored.ignore("alpha")
        XCTAssertNil(AgentHealth.badge(mcp: check, sync: nil, ignoring: ignored))
        let split = AgentHealth.split(results, ignoring: ignored)
        XCTAssertTrue(split.problems.isEmpty)
        XCTAssertEqual(split.ignored, [IgnoredServer(name: "alpha", state: .down)])
        XCTAssertEqual(split.healthy, servers(("beta", .connected)))
    }

    func testNonIgnoredDownServerStillLightsTheDot() {
        var ignored = IgnoredServers()
        ignored.ignore("alpha")
        let check = MCPCheck.servers(servers(("alpha", .down), ("beta", .down)))
        XCTAssertEqual(AgentHealth.badge(mcp: check, sync: nil, ignoring: ignored), .warning)
    }

    func testNeedsSignInAloneHasNoDot() {
        let check = MCPCheck.servers(servers(("alpha", .needsSignIn)))
        XCTAssertNil(AgentHealth.badge(mcp: check, sync: nil, ignoring: IgnoredServers()))
        XCTAssertEqual(AgentHealth.split(check.servers, ignoring: IgnoredServers()).problems.count, 1)
    }

    func testSyncDriftLightsTheDotEvenWhenServersAreIgnored() {
        var ignored = IgnoredServers()
        ignored.ignore("alpha")
        let sync = SyncCheck.drift(pending: ["would write f"], warnings: [])
        XCTAssertEqual(AgentHealth.badge(mcp: .servers(servers(("alpha", .down))), sync: sync, ignoring: ignored), .warning)
        XCTAssertNil(AgentHealth.badge(mcp: nil, sync: .inSync(warnings: ["w"]), ignoring: ignored))
        XCTAssertNil(AgentHealth.badge(mcp: .unreadable(.timedOut), sync: .unreadable(.failed), ignoring: ignored))
    }

    func testIgnoredServerThatReconnectsStaysIgnoredAndShowsConnected() {
        var ignored = IgnoredServers()
        ignored.ignore("alpha")
        let split = AgentHealth.split(servers(("alpha", .connected)), ignoring: ignored)
        XCTAssertEqual(split.ignored, [IgnoredServer(name: "alpha", state: .connected)])
        XCTAssertTrue(split.healthy.isEmpty)
        XCTAssertTrue(split.problems.isEmpty)
    }

    func testMatchIsExactNameOnly() {
        var ignored = IgnoredServers()
        ignored.ignore("foo")
        let results = servers(("foo", .down), ("foo bar", .down), ("plugin:foo", .down), ("Foo", .down))
        let split = AgentHealth.split(results, ignoring: ignored)
        XCTAssertEqual(split.problems.map(\.name), ["foo bar", "plugin:foo", "Foo"])
        XCTAssertEqual(split.ignored.map(\.name), ["foo"])
    }

    func testProblemsListDownBeforeNeedsSignIn() {
        let results = servers(("a", .needsSignIn), ("b", .down), ("c", .needsSignIn), ("d", .down))
        XCTAssertEqual(AgentHealth.split(results, ignoring: IgnoredServers()).problems.map(\.name), ["b", "d", "a", "c"])
    }

    func testOtherStatesAreNotProblemsOrConnected() {
        let split = AgentHealth.split(servers(("a", .other), ("b", .connected)), ignoring: IgnoredServers())
        XCTAssertTrue(split.problems.isEmpty)
        XCTAssertEqual(split.healthy.count, 2)
        XCTAssertEqual(split.connectedCount, 1)
    }

    func testNamesWithColonsAndSpacesSurviveSaveAndLoad() throws {
        let suite = "KoolsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var ignored = IgnoredServers()
        ignored.ignore("plugin:x:y")
        ignored.ignore("claude.ai Some Server")
        ignored.save(to: defaults)
        XCTAssertEqual(IgnoredServers.load(from: defaults).names, ["plugin:x:y", "claude.ai Some Server"])
        XCTAssertEqual(defaults.stringArray(forKey: "agentHealth.ignoredServers"), ["plugin:x:y", "claude.ai Some Server"])
    }

    func testNamesAbsentFromResultsStaySavedAndListed() {
        var ignored = IgnoredServers()
        ignored.ignore("gone")
        let split = AgentHealth.split(servers(("alpha", .connected)), ignoring: ignored)
        XCTAssertEqual(split.ignored, [IgnoredServer(name: "gone", state: nil)])
        XCTAssertEqual(ignored.names, ["gone"])
    }

    func testFailedOrUnreadableChecksNeverTouchTheIgnoredList() {
        var ignored = IgnoredServers()
        ignored.ignore("alpha")
        let before = ignored
        for check in [MCPCheck.unreadable(.timedOut), .unreadable(.failed), .unreadable(.unrecognised), .notInstalled, .noServers] {
            let split = AgentHealth.split(check.servers, ignoring: ignored)
            XCTAssertTrue(split.problems.isEmpty)
            XCTAssertEqual(split.ignored, [IgnoredServer(name: "alpha", state: nil)])
            XCTAssertEqual(ignored, before)
        }
    }

    func testStopIgnoringBringsTheProblemBack() {
        var ignored = IgnoredServers()
        ignored.ignore("alpha")
        let check = MCPCheck.servers(servers(("alpha", .down)))
        XCTAssertNil(AgentHealth.badge(mcp: check, sync: nil, ignoring: ignored))
        ignored.stopIgnoring("alpha")
        XCTAssertEqual(AgentHealth.badge(mcp: check, sync: nil, ignoring: ignored), .warning)
        XCTAssertEqual(AgentHealth.split(check.servers, ignoring: ignored).problems.map(\.name), ["alpha"])
    }

    func testIgnoringTwiceAndResetAndSavedRepair() {
        var ignored = IgnoredServers(saved: ["a", "", "a", "b"])
        XCTAssertEqual(ignored.names, ["a", "b"])
        ignored.ignore("a")
        XCTAssertEqual(ignored.names, ["a", "b"])
        ignored.reset()
        XCTAssertTrue(ignored.names.isEmpty)
    }
}
