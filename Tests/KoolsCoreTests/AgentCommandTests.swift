import Darwin
@testable import KoolsCore
import XCTest

/// Runs throwaway shell commands; nothing here touches claude or agents-sync.
final class AgentRunnerTests: XCTestCase {
    private func sh(_ script: String, timeout: TimeInterval = 10, grace: TimeInterval = 1, limit: Int = 1_000_000) -> AgentCommandResult {
        AgentRunner.run(executable: "/bin/sh", arguments: ["-c", script], timeout: timeout, killGrace: grace, outputLimit: limit)
    }

    private func isAlive(_ pid: pid_t) -> Bool {
        // Wait briefly: a killed process is reaped a moment later.
        for _ in 0..<20 {
            if kill(pid, 0) != 0 { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return true
    }

    func testTheTwoCommandsAreFixed() {
        XCTAssertEqual(AgentCommand.mcpList.arguments, ["-ilc", "cd ~ && exec claude mcp list"])
        XCTAssertEqual(AgentCommand.mcpList.timeout, 60)
        XCTAssertEqual(AgentCommand.syncCheck.arguments, ["-ilc", "cd ~ && exec ~/.agents/bin/agents-sync --check"])
        XCTAssertEqual(AgentCommand.syncCheck.timeout, 30)
        XCTAssertEqual(AgentCommand.executable, "/bin/zsh")
    }

    func testCapturesOutputAndExitCode() {
        let result = sh("echo out; echo err >&2; exit 3")
        XCTAssertEqual(result, AgentCommandResult(exitCode: 3, stdout: "out\n", stderr: "err\n"))
    }

    func testBigOutputOnBothStreamsDoesNotDeadlock() {
        let start = Date()
        let result = sh("head -c 300000 /dev/zero | tr '\\0' a; head -c 300000 /dev/zero | tr '\\0' b >&2")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.count, 300_000)
        XCTAssertEqual(result.stderr.count, 300_000)
        XCTAssertFalse(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
    }

    func testOutputIsCappedButStillDrained() {
        let result = sh("head -c 3000000 /dev/zero | tr '\\0' a", limit: 1000)
        XCTAssertEqual(result.exitCode, 0, "the child must not block on a full pipe")
        XCTAssertEqual(result.stdout.count, 1000)
    }

    func testStdinIsEmpty() {
        let start = Date()
        let result = sh("cat; echo done")
        XCTAssertEqual(result.stdout, "done\n")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testMissingExecutableAndExit127() {
        XCTAssertEqual(AgentRunner.run(executable: "/nonexistent/tool", arguments: [], timeout: 5).exitCode, 127)
        XCTAssertEqual(sh("exit 127").exitCode, 127)
    }

    func testHungCommandEndsWithinItsLimit() {
        let start = Date()
        let result = sh("sleep 30", timeout: 0.5, grace: 0.5)
        XCTAssertTrue(result.timedOut)
        XCTAssertNil(result.exitCode)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
    }

    func testCommandThatIgnoresSigtermIsKilled() {
        let start = Date()
        let result = sh("trap '' TERM; echo $$; while :; do sleep 1; done", timeout: 0.5, grace: 0.5)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        let pid = pid_t(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        XCTAssertGreaterThan(pid, 1)
        XCTAssertFalse(isAlive(pid), "SIGKILL follows SIGTERM")
    }

    func testTimeoutKillsTheWholeProcessGroup() {
        let result = sh("sleep 60 & echo $!; wait", timeout: 0.5, grace: 0.5)
        XCTAssertTrue(result.timedOut)
        let pid = pid_t(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        XCTAssertGreaterThan(pid, 1)
        XCTAssertFalse(isAlive(pid))
    }

    func testGrandchildHoldingThePipeDoesNotHoldUsUp() {
        let start = Date()
        let result = sh("sleep 60 & echo $!; echo hi", timeout: 20)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "returns once the command itself has exited")
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.stdout.hasSuffix("hi\n"))
        let pid = pid_t(result.stdout.split(separator: "\n").first.map(String.init) ?? "") ?? 0
        XCTAssertGreaterThan(pid, 1)
        XCTAssertFalse(isAlive(pid), "leftovers of the command are cleaned up")
    }

    func testRunsOffTheCallingThread() async {
        let result = await AgentRunner.runOffMain(executable: "/bin/sh", arguments: ["-c", "echo hi"], timeout: 5)
        XCTAssertEqual(result.stdout, "hi\n")
    }
}
