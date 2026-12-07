import Darwin
import Foundation

/// What a finished command left behind. Held in memory only: never logged,
/// saved or shown, because `claude mcp list` prints URLs with secret tokens.
public struct AgentCommandResult: Sendable, Equatable {
    /// nil when a signal ended the process.
    public var exitCode: Int32?
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool

    public init(exitCode: Int32?, stdout: String = "", stderr: String = "", timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

/// The only two commands the Agents tab can run. There is no way to pass an
/// argument in: both lines are constants.
///
/// They go through a login, interactive zsh because a Finder-launched app has
/// a bare PATH with no `claude` or node, and `agents-sync` needs the newer
/// python that the user's shell setup provides.
public enum AgentCommand: Sendable {
    /// Lists the MCP servers Claude Code is configured with. Claude Code starts
    /// each one to see whether it answers, so this runs only on a button press.
    case mcpList
    /// Shows what the shared agent config would change; writes nothing.
    case syncCheck

    public static let executable = "/bin/zsh"

    public var arguments: [String] {
        switch self {
        case .mcpList: ["-ilc", "cd ~ && exec claude mcp list"]
        case .syncCheck: ["-ilc", "cd ~ && exec ~/.agents/bin/agents-sync --check"]
        }
    }

    public var timeout: TimeInterval {
        switch self {
        case .mcpList: 60
        case .syncCheck: 30
        }
    }
}

/// Runs a command to completion or to its deadline, whichever comes first.
public enum AgentRunner {
    public static func run(_ command: AgentCommand) async -> AgentCommandResult {
        await runOffMain(executable: AgentCommand.executable, arguments: command.arguments, timeout: command.timeout)
    }

    /// Blocks a background thread, never the caller's.
    static func runOffMain(executable: String, arguments: [String], timeout: TimeInterval) async -> AgentCommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: run(executable: executable, arguments: arguments, timeout: timeout))
            }
        }
    }

    /// Starts the program in its own session (so a group kill reaches its
    /// children and it has no terminal), with an empty stdin. Both output
    /// streams are drained together into memory up to `outputLimit` bytes each;
    /// the rest is read and dropped so the child never blocks on a full pipe.
    ///
    /// At the deadline the group gets SIGTERM, then SIGKILL after `killGrace`
    /// (an interactive zsh ignores SIGTERM). Once the command itself has exited,
    /// output is read for a moment longer and then abandoned, so a child that
    /// kept a pipe open can't hold the caller; whatever is left in its group is
    /// killed.
    static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        killGrace: TimeInterval = 2,
        outputLimit: Int = 1 << 20
    ) -> AgentCommandResult {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else { return AgentCommandResult(exitCode: nil) }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0]); close(outPipe[1])
            return AgentCommandResult(exitCode: nil)
        }

        // Keep a process spawned elsewhere at the same moment from inheriting these.
        for fd in outPipe + errPipe { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        guard let pid = spawn(executable, arguments, stdout: outPipe[1], stderr: errPipe[1]) else {
            for fd in outPipe + errPipe { close(fd) }
            return AgentCommandResult(exitCode: 127)
        }
        close(outPipe[1])
        close(errPipe[1])
        for fd in [outPipe[0], errPipe[0]] { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }

        var collected: [Int32: Data] = [outPipe[0]: Data(), errPipe[0]: Data()]
        var open = [outPipe[0], errPipe[0]]
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let deadline = now() + timeout
        var exitedAt: TimeInterval?
        var timedOut = false

        while true {
            if exitedAt == nil, hasExited(pid) { exitedAt = now() }
            // The command is gone but something still holds a pipe: stop waiting for it.
            if let exitedAt, open.isEmpty || now() - exitedAt > 0.3 { break }
            if exitedAt == nil, now() >= deadline {
                timedOut = true
                break
            }

            var fds = open.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            _ = poll(&fds, nfds_t(fds.count), 50)
            for entry in fds where entry.revents != 0 {
                while true {
                    let count = read(entry.fd, &buffer, buffer.count)
                    if count > 0 {
                        let room = max(0, outputLimit - collected[entry.fd, default: Data()].count)
                        collected[entry.fd]?.append(contentsOf: buffer[0..<min(count, room)])
                    } else if count < 0, errno == EINTR {
                        continue
                    } else if count < 0, errno == EAGAIN {
                        break
                    } else {
                        open.removeAll { $0 == entry.fd }
                        break
                    }
                }
            }
        }

        if timedOut {
            killpg(pid, SIGTERM)
            let graceEnd = now() + killGrace
            while !hasExited(pid), now() < graceEnd { usleep(20_000) }
        }
        // The leader is still a zombie here, so its pid can't have been reused.
        killpg(pid, SIGKILL)
        let status = reap(pid)

        for fd in [outPipe[0], errPipe[0]] { close(fd) }
        return AgentCommandResult(
            exitCode: status.flatMap { $0 & 0x7f == 0 ? Int32(($0 >> 8) & 0xff) : nil },
            stdout: String(decoding: collected[outPipe[0]] ?? Data(), as: UTF8.self),
            stderr: String(decoding: collected[errPipe[0]] ?? Data(), as: UTF8.self),
            timedOut: timedOut
        )
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func spawn(_ executable: String, _ arguments: [String], stdout: Int32, stderr: Int32) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)

        // New session: no terminal, and the pid is also the process group id.
        // Close every other descriptor, and start with default signal handling.
        var none = sigset_t()
        var all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &actions, &attributes, argv, envp) == 0 else { return nil }
        return pid
    }

    /// Whether the child has exited, without reaping it.
    private static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid != 0
    }

    /// Collects the exit status; gives up after a few seconds so a process
    /// stuck in the kernel can't hold the caller.
    private static func reap(_ pid: pid_t) -> Int32? {
        var status: Int32 = 0
        let end = now() + 3
        while now() < end {
            if waitpid(pid, &status, WNOHANG) == pid { return status }
            usleep(10_000)
        }
        return nil
    }
}
