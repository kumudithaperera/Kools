import AppKit
import Foundation
import KoolsCore
import Observation

/// What the Agents tab knows. Results live here, not in the view, so closing
/// the panel never cancels or loses a check.
///
/// Nothing runs by itself. Opening the tab reads the config sync status and the
/// session folder sizes. The MCP check starts every configured MCP server as a
/// child process, so it runs only when the user presses Check Now.
@MainActor
@Observable
final class AgentHealthModel {
    private(set) var mcp: MCPCheck?
    private(set) var mcpCheckedAt: Date?
    private(set) var isCheckingMCP = false
    private(set) var sync: SyncCheck?
    private(set) var syncCheckedAt: Date?
    private(set) var isCheckingSync = false
    private(set) var sessions: SessionSummary?
    private(set) var sessionsLoadedAt: Date?
    private(set) var isLoadingSessions = false
    private(set) var isRemoving = false
    /// Result of the last cleanup, shown at the top of the tab.
    private(set) var notice: String?

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private var reloadSessionsAfterLoad = false
    @ObservationIgnored private let home = FileManager.default.homeDirectoryForCurrentUser
    private static let staleAfter: TimeInterval = 30

    init(preferences: Preferences) {
        self.preferences = preferences
    }

    // MARK: What the tab shows

    var ignored: IgnoredServers { preferences.ignoredServers }

    /// The panel and the tab dot both read this.
    var attention: MCPAttention { AgentHealth.split(mcp?.servers, ignoring: ignored) }

    var badge: StatusBadge? { AgentHealth.badge(mcp: mcp, sync: sync, ignoring: ignored) }

    func ignore(_ name: String) { preferences.ignoredServers.ignore(name) }
    func stopIgnoring(_ name: String) { preferences.ignoredServers.stopIgnoring(name) }

    // MARK: Checks

    /// Reads the cheap things when the tab appears; never the MCP servers.
    func refreshIfStale() {
        if sync == nil || isStale(syncCheckedAt) { checkSync() }
        if sessions == nil || isStale(sessionsLoadedAt) { loadSessions() }
    }

    func checkMCP() {
        guard !isCheckingMCP else { return }
        isCheckingMCP = true
        Task {
            let result = await AgentRunner.run(.mcpList)
            mcp = AgentHealth.parseMCP(result)
            mcpCheckedAt = Date()
            isCheckingMCP = false
        }
    }

    func checkSync() {
        guard !isCheckingSync else { return }
        let script = home.appendingPathComponent(".agents/bin/agents-sync").path
        guard FileManager.default.isExecutableFile(atPath: script) else {
            sync = .notInstalled
            return
        }
        isCheckingSync = true
        Task {
            let result = await AgentRunner.run(.syncCheck)
            sync = AgentHealth.parseSync(result)
            syncCheckedAt = Date()
            isCheckingSync = false
        }
    }

    func loadSessions() {
        // A request during a load runs again afterwards, so a removal never ends on the older result.
        guard !isLoadingSessions else {
            reloadSessionsAfterLoad = true
            return
        }
        isLoadingSessions = true
        let home = home
        Task {
            sessions = await Task.detached { AgentSessions.summary(home: home) }.value
            sessionsLoadedAt = Date()
            isLoadingSessions = false
            if reloadSessionsAfterLoad {
                reloadSessionsAfterLoad = false
                loadSessions()
            }
        }
    }

    private func isStale(_ date: Date?) -> Bool {
        date.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? true
    }

    // MARK: Cleanup

    func removeEmptyFolders() {
        guard !isRemoving, let folders = sessions?.emptyProjects, !folders.isEmpty else { return }
        guard Self.confirmRemoval(count: folders.count) else { return }
        isRemoving = true
        let home = home
        Task {
            let removed = await Task.detached { AgentSessions.removeEmptyProjects(folders, home: home) }.value
            notice = removed == folders.count
                ? "Removed \(removed) empty folder\(removed == 1 ? "" : "s")"
                : "Removed \(removed) of \(folders.count) empty folders; the rest changed since the scan"
            isRemoving = false
            loadSessions()
        }
    }

    private static func confirmRemoval(count: Int) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = count == 1 ? "Remove 1 empty folder?" : "Remove \(count) empty folders?"
        alert.informativeText = """
        Location: ~/.claude/projects

        These folders hold no files at all, not even hidden ones, and none has changed in the last 24 hours. \
        Only the folders go. No transcripts or other files are involved, and each folder is checked again right before it is removed.
        """
        let remove = alert.addButton(withTitle: "Remove")
        remove.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}
