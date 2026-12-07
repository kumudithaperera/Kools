import Foundation

/// What `claude mcp list` says about one MCP server.
public enum MCPState: Sendable, Equatable {
    case connected
    case down
    case needsSignIn
    /// Paused or disabled: not a problem, not connected either.
    case other
}

/// A server's name and state; nothing else from its output is kept. The lines
/// carry URLs with secret tokens, so a command, a URL or an error text never
/// gets this far.
public struct MCPServer: Sendable, Equatable, Hashable {
    public let name: String
    public let state: MCPState

    public init(name: String, state: MCPState) {
        self.name = name
        self.state = state
    }
}

/// Why a check gave no answer. Fixed texts only, never command output.
public enum UnreadableReason: Sendable, Equatable {
    case timedOut
    case failed
    case unrecognised

    public var message: String {
        switch self {
        case .timedOut: "It took too long"
        case .failed: "The command failed"
        case .unrecognised: "The output wasn't recognised"
        }
    }
}

public enum MCPCheck: Sendable, Equatable {
    case servers([MCPServer])
    case noServers
    /// No answer. Never read as "all connected".
    case unreadable(UnreadableReason)
    /// The `claude` command isn't there.
    case notInstalled

    public var servers: [MCPServer]? {
        if case .servers(let servers) = self { return servers }
        return nil
    }
}

public enum SyncCheck: Sendable, Equatable {
    case inSync(warnings: [String])
    /// `agents-sync --check` listed changes it would make.
    case drift(pending: [String], warnings: [String])
    /// No answer. Never read as "in sync".
    case unreadable(UnreadableReason)
    case notInstalled

    public var isDrift: Bool {
        if case .drift = self { return true }
        return false
    }
}

/// MCP server names the user chose to stop being warned about. Names only,
/// matched exactly. Ignoring changes what Kools shows and nothing else.
public struct IgnoredServers: Equatable, Sendable {
    public static let defaultsKey = "agentHealth.ignoredServers"

    public private(set) var names: [String]

    /// Drops empty and repeated names from a saved list.
    public init(saved: [String] = []) {
        var names: [String] = []
        for name in saved where !name.isEmpty && !names.contains(name) { names.append(name) }
        self.names = names
    }

    public func contains(_ name: String) -> Bool { names.contains(name) }

    public mutating func ignore(_ name: String) {
        guard !name.isEmpty, !names.contains(name) else { return }
        names.append(name)
    }

    public mutating func stopIgnoring(_ name: String) {
        names.removeAll { $0 == name }
    }

    public mutating func reset() { names = [] }

    public static func load(from defaults: UserDefaults) -> IgnoredServers {
        IgnoredServers(saved: defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(names, forKey: Self.defaultsKey)
    }
}

/// An ignored name with what the latest check says about it; nil when the
/// check doesn't list it (or there is no usable check).
public struct IgnoredServer: Sendable, Equatable {
    public let name: String
    public let state: MCPState?

    public init(name: String, state: MCPState?) {
        self.name = name
        self.state = state
    }
}

/// The servers of one check, split for display. The panel and the tab dot both
/// read this, so they can't disagree.
public struct MCPAttention: Sendable, Equatable {
    /// Down first, then needs sign-in; ignored servers are not here.
    public var problems: [MCPServer]
    /// Connected or paused servers that aren't ignored.
    public var healthy: [MCPServer]
    /// Every saved ignored name, whether or not the check lists it.
    public var ignored: [IgnoredServer]

    public var connectedCount: Int { healthy.filter { $0.state == .connected }.count }
    public var hasDown: Bool { problems.contains { $0.state == .down } }
}

public enum AgentHealth {
    /// Most lines a result keeps, and the longest line; output is never shown whole.
    static let maxLines = 20
    static let maxLineLength = 200

    private static let glyphs: [Character: MCPState] = [
        "✔": .connected,
        "✘": .down,
        "!": .needsSignIn,
        "⏸": .other,
        "⊘": .other,
    ]

    // MARK: MCP

    /// Reads `claude mcp list`. A line is a server only if it holds ` - `
    /// followed by a known status glyph; the last such spot wins, because the
    /// status ends the line and the text before it is a command or URL.
    public static func parseMCP(_ result: AgentCommandResult) -> MCPCheck {
        if result.timedOut { return .unreadable(.timedOut) }
        if result.exitCode == 127 { return .notInstalled }
        guard result.exitCode == 0 else { return .unreadable(.failed) }

        let lines = result.stdout.split(whereSeparator: \.isNewline)
        // A line with a known status marks the output as a server list; only then
        // are lines with an unknown status kept (as `.other`) instead of dropped,
        // so a new status shows up rather than vanishing.
        if lines.contains(where: { mcpServer(in: $0) != nil }) {
            var seen = Set<String>()
            let servers = lines.compactMap { mcpServer(in: $0) ?? mcpServer(in: $0, unknownStatus: true) }
            return .servers(servers.filter { seen.insert($0.name).inserted })
        }
        if lines.contains(where: { $0.hasPrefix("No MCP servers configured") }) { return .noServers }
        return .unreadable(.unrecognised)
    }

    private static func mcpServer(in line: Substring, unknownStatus: Bool = false) -> MCPServer? {
        var end = line.endIndex
        var lastDash: Range<String.Index>?
        while let dash = line.range(of: " - ", options: .backwards, range: line.startIndex..<end) {
            end = dash.lowerBound
            lastDash = lastDash ?? dash
            if unknownStatus { continue }
            let status = line[dash.upperBound...]
            guard let glyph = status.first, var state = glyphs[glyph] else { continue }
            let afterGlyph = status.dropFirst().first
            guard afterGlyph == nil || afterGlyph == " " else { continue }
            // "!" also marks other warnings, e.g. a server that connected but failed to load its tools.
            if glyph == "!", !status.lowercased().contains("auth") { state = .other }
            return server(head: line[..<dash.lowerBound], state: state)
        }
        // Real statuses are a symbol and text; requiring a non-letter first keeps prose and path lines out.
        guard unknownStatus, let dash = lastDash,
              let first = line[dash.upperBound...].first, !first.isLetter, !first.isNumber, !first.isWhitespace else { return nil }
        return server(head: line[..<dash.lowerBound], state: .other)
    }

    private static func server(head: Substring, state: MCPState) -> MCPServer? {
        guard let colon = head.range(of: ": ") else { return nil }
        let name = head[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : MCPServer(name: name, state: state)
    }

    // MARK: Sync

    /// Reads `agents-sync --check`. Only the `would ` lines on stdout, an
    /// `in sync` line, and the `warning: ` lines on stderr count; anything else
    /// (a shell's rc files may print) is ignored.
    public static func parseSync(_ result: AgentCommandResult) -> SyncCheck {
        if result.timedOut { return .unreadable(.timedOut) }
        if result.exitCode == 127 { return .notInstalled }
        guard result.exitCode == 0 else { return .unreadable(.failed) }

        let out = result.stdout.split(whereSeparator: \.isNewline)
        let pending = capped(out.filter { $0.hasPrefix("would ") })
        let warnings = capped(result.stderr.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("warning: ") }
            .map { $0.dropFirst("warning: ".count) })
        if !pending.isEmpty { return .drift(pending: pending, warnings: warnings) }
        if out.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "in sync" }) {
            return .inSync(warnings: warnings)
        }
        return .unreadable(.unrecognised)
    }

    private static func capped(_ lines: [Substring]) -> [String] {
        lines.prefix(maxLines).map { String($0.prefix(maxLineLength)) }
    }

    // MARK: Ignoring and the tab dot

    public static func split(_ servers: [MCPServer]?, ignoring ignored: IgnoredServers) -> MCPAttention {
        let rest = (servers ?? []).filter { !ignored.contains($0.name) }
        return MCPAttention(
            problems: rest.filter { $0.state == .down } + rest.filter { $0.state == .needsSignIn },
            healthy: rest.filter { $0.state == .connected || $0.state == .other },
            ignored: ignored.names.map { name in
                IgnoredServer(name: name, state: servers?.first { $0.name == name }?.state)
            }
        )
    }

    /// The dot on the Agents tab: a server that is down (and not ignored) or
    /// drifted config. A server that only needs sign-in, or a check that failed,
    /// gives no dot.
    public static func badge(mcp: MCPCheck?, sync: SyncCheck?, ignoring ignored: IgnoredServers) -> StatusBadge? {
        let down = split(mcp?.servers, ignoring: ignored).hasDown
        return down || sync?.isDrift == true ? .warning : nil
    }
}
