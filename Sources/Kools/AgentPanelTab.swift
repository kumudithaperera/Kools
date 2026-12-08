import KoolsCore
import SwiftUI

/// Agent health inside the panel: MCP servers, config sync and session data.
/// The tab scrolls; the toolbar stays put.
struct AgentPanelTab: View {
    let model: AgentHealthModel
    @State private var showIgnored = false
    @State private var showPending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            toolbar
            if let notice = model.notice {
                Text(notice)
                    .font(.caption)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: Metrics.rowCorner))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if nothingApplies {
                        Text("Nothing to show. This tab looks for the claude command, ~/.agents/bin/agents-sync, and the folders ~/.claude/projects and ~/.t3/scratch.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 30)
                            .padding(.horizontal, 12)
                    }
                    if model.mcp != .notInstalled { mcpSection }
                    if model.sync != .notInstalled, model.sync != nil || model.isCheckingSync { syncSection }
                    if hasSessions { sessionsSection }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear { model.refreshIfStale() }
    }

    private var hasSessions: Bool {
        model.sessions?.claudeProjects != nil || model.sessions?.t3Scratch != nil
    }

    /// Every tool is missing: claude is absent, no sync script, no session folders.
    private var nothingApplies: Bool {
        model.mcp == .notInstalled && model.sync == .notInstalled && model.sessions != nil && !hasSessions
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 6) {
            let problems = model.attention.problems.count + (model.sync?.isDrift == true ? 1 : 0)
            Text("Agents").font(.callout.weight(.medium))
            if problems > 0 {
                Text("· \(problems) need attention")
                    .font(.callout)
                    .foregroundStyle(model.badge == nil ? .orange : .red)
            }
            Spacer()
            Button {
                model.checkSync()
                model.loadSessions()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Check the config sync and the session folders again. MCP servers are only checked with Check Now.")
            .disabled(model.isCheckingSync || model.isLoadingSessions)
        }
        .buttonStyle(.borderless)
    }

    private func title(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 6)
    }

    private func line(_ text: String, symbol: String, color: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: MCP servers

    private var mcpSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            title("MCP servers")
            Card {
                VStack(alignment: .leading, spacing: 6) {
                    mcpHeader
                    mcpBody
                    if !model.attention.ignored.isEmpty { ignoredGroup }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
        }
    }

    private var mcpHeader: some View {
        HStack(spacing: 6) {
            if model.isCheckingMCP {
                ProgressView().controlSize(.small)
                Text("Checking… this can take a minute")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let checked = model.mcpCheckedAt {
                Text("Checked \(checked.formatted(.relative(presentation: .named)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Not checked")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Check Now") { model.checkMCP() }
                .controlSize(.small)
                .disabled(model.isCheckingMCP)
                .help("Runs claude mcp list, which starts every MCP server Claude Code has. They run as children of Kools and may inherit its Accessibility permission.")
        }
    }

    @ViewBuilder
    private var mcpBody: some View {
        switch model.mcp {
        case nil:
            if !model.isCheckingMCP {
                Text("Check Now starts each MCP server Claude Code has configured, so it only runs when you press it. The servers run as children of Kools and may inherit Kools' Accessibility permission.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .noServers:
            line("No MCP servers configured", symbol: "minus.circle", color: .secondary)
        case .unreadable(let reason):
            line("Couldn't check: \(reason.message)", symbol: "questionmark.circle.fill", color: .orange)
        case .notInstalled:
            EmptyView()
        case .servers:
            let attention = model.attention
            ForEach(attention.problems, id: \.name) { server in
                serverRow(server.name, state: server.state, action: "Ignore") { model.ignore(server.name) }
            }
            ForEach(attention.healthy.filter { $0.state == .other }, id: \.name) { server in
                serverRow(server.name, state: server.state, action: nil) {}
            }
            if attention.connectedCount > 0 {
                line("\(attention.connectedCount) connected", symbol: "checkmark.circle.fill", color: .green)
            } else if attention.problems.isEmpty, attention.healthy.isEmpty, attention.ignored.isEmpty {
                line("No servers listed", symbol: "minus.circle", color: .secondary)
            }
        }
    }

    private func serverRow(_ name: String, state: MCPState?, action: String?, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: Self.symbol(for: state))
                .foregroundStyle(Self.color(for: state))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(name).font(.callout).lineLimit(1).truncationMode(.middle)
                Text(Self.label(for: state)).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let action {
                Button(action, action: perform)
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("\(action) \(name)")
            }
        }
    }

    private var ignoredGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { showIgnored.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(showIgnored ? 90 : 0))
                    Text("Ignored (\(model.attention.ignored.count))")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(showIgnored ? "Expanded" : "Collapsed")
            if showIgnored {
                ForEach(model.attention.ignored, id: \.name) { server in
                    serverRow(server.name, state: server.state, action: "Stop Ignoring") { model.stopIgnoring(server.name) }
                }
                Text("Ignoring only hides a server here. It stays on in Claude Code, and Check Now still starts it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static func symbol(for state: MCPState?) -> String {
        switch state {
        case .connected: "checkmark.circle.fill"
        case .down: "xmark.octagon.fill"
        case .needsSignIn: "key.fill"
        case .other: "questionmark.circle.fill"
        case nil: "questionmark.circle"
        }
    }

    private static func color(for state: MCPState?) -> Color {
        switch state {
        case .connected: .green
        case .down: .red
        case .needsSignIn: .orange
        case .other, nil: .secondary
        }
    }

    private static func label(for state: MCPState?) -> String {
        switch state {
        case .connected: "Connected"
        case .down: "Down"
        case .needsSignIn: "Needs sign-in"
        case .other: "Other status"
        case nil: "No state yet"
        }
    }

    // MARK: Config sync

    private var syncSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            title("Config sync")
            Card {
                VStack(alignment: .leading, spacing: 6) {
                    switch model.sync {
                    case nil, .notInstalled:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Checking…").font(.caption).foregroundStyle(.secondary)
                        }
                    case .inSync(let warnings):
                        line("~/.agents is in sync", symbol: "checkmark.circle.fill", color: .green)
                        warningLines(warnings)
                    case .drift(let pending, let warnings):
                        Button {
                            withAnimation(.snappy(duration: 0.2)) { showPending.toggle() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.bold))
                                    .rotationEffect(.degrees(showPending ? 90 : 0))
                                Label("\(pending.count) change\(pending.count == 1 ? "" : "s") pending", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.red)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        if showPending {
                            ForEach(pending, id: \.self) { change in
                                Text(change)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                            }
                        }
                        Text("Run agents-sync in a terminal to apply them. Kools only looks.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        warningLines(warnings)
                    case .unreadable(let reason):
                        line("Couldn't check: \(reason.message)", symbol: "questionmark.circle.fill", color: .orange)
                    }
                    if let checked = model.syncCheckedAt {
                        Text("Checked \(checked.formatted(.relative(presentation: .named)))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
        }
    }

    @ViewBuilder
    private func warningLines(_ warnings: [String]) -> some View {
        ForEach(warnings, id: \.self) { warning in
            line(warning, symbol: "exclamationmark.circle", color: .orange)
        }
    }

    // MARK: Session data

    private var sessionsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            title("Session data")
            Card {
                VStack(alignment: .leading, spacing: 6) {
                    if let sessions = model.sessions {
                        if let claude = sessions.claudeProjects {
                            stats("Claude projects", claude)
                        }
                        if let scratch = sessions.t3Scratch {
                            stats("T3 scratch", scratch)
                        }
                        if !sessions.emptyProjects.isEmpty {
                            let count = sessions.emptyProjects.count
                            Button("Remove \(count) Empty Folder\(count == 1 ? "" : "s")…", role: .destructive) {
                                model.removeEmptyFolders()
                            }
                            .controlSize(.small)
                            .disabled(model.isRemoving || model.isLoadingSessions)
                        }
                    }
                    Text("Claude Code deletes old transcripts itself (30 days unless cleanupPeriodDays says otherwise) and keeps memory.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
        }
    }

    private func stats(_ name: String, _ stats: FolderStats) -> some View {
        HStack {
            Text(name).font(.callout)
            Spacer()
            Text("\(stats.folders) folder\(stats.folders == 1 ? "" : "s") · \(stats.bytes.formatted(.byteCount(style: .file)))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
