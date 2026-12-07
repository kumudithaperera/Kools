import Darwin
import Foundation

/// How many folders a session store holds and how much space they take.
public struct FolderStats: Sendable, Equatable {
    public var folders: Int
    public var bytes: Int64

    public init(folders: Int, bytes: Int64) {
        self.folders = folders
        self.bytes = bytes
    }
}

public struct SessionSummary: Sendable, Equatable {
    /// `~/.claude/projects`; nil when it isn't there.
    public var claudeProjects: FolderStats?
    /// `~/.t3/scratch`; counted only, Kools never deletes in it.
    public var t3Scratch: FolderStats?
    /// Claude project folders that hold no files at all and are over a day old.
    public var emptyProjects: [URL]

    public init(claudeProjects: FolderStats?, t3Scratch: FolderStats?, emptyProjects: [URL]) {
        self.claudeProjects = claudeProjects
        self.t3Scratch = t3Scratch
        self.emptyProjects = emptyProjects
    }
}

/// Sizes of the agent session folders, and removal of empty Claude project
/// folders. Nothing here opens a transcript, follows a symlink or deletes a file.
public enum AgentSessions {
    /// A folder must be older than this to count as empty, so one that Claude
    /// Code is just setting up is left alone.
    public static let minimumAge: TimeInterval = 24 * 3600

    public static func projectsFolder(home: URL) -> URL {
        home.appendingPathComponent(".claude/projects", isDirectory: true)
    }

    public static func summary(home: URL, now: Date = Date()) -> SessionSummary {
        let projects = projectsFolder(home: home)
        let scratch = home.appendingPathComponent(".t3/scratch", isDirectory: true)
        let cutoff = now.addingTimeInterval(-minimumAge)
        let empty = children(of: projects.path)
            .filter { isEmptyTree($0, cutoff: cutoff) }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        return SessionSummary(claudeProjects: stats(of: projects.path), t3Scratch: stats(of: scratch.path), emptyProjects: empty)
    }

    /// Removes the given folders, each only if it is still empty right now, and
    /// returns how many went. Anything that isn't a direct child of the projects
    /// folder is refused. Folders go bottom-up with rmdir(2), which itself fails
    /// on a folder that holds anything, so a file that arrives mid-way survives.
    public static func removeEmptyProjects(_ folders: [URL], home: URL, now: Date = Date()) -> Int {
        let projects = projectsFolder(home: home).standardizedFileURL.path
        let cutoff = now.addingTimeInterval(-minimumAge)
        var removed = 0
        for folder in folders {
            let url = folder.standardizedFileURL
            guard url.deletingLastPathComponent().path == projects, !url.lastPathComponent.isEmpty,
                  isEmptyTree(url.path, cutoff: cutoff), removeBottomUp(url.path) else { continue }
            removed += 1
        }
        return removed
    }

    // MARK: Walking

    private struct Entry {
        var mode: mode_t
        var size: Int64
        var modified: Date
        var isDirectory: Bool { mode & S_IFMT == S_IFDIR }
        var isFile: Bool { mode & S_IFMT == S_IFREG }
    }

    /// lstat: a symlink is reported as a symlink, never as what it points to.
    private static func entry(_ path: String) -> Entry? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let time = info.st_mtimespec
        return Entry(
            mode: info.st_mode,
            size: Int64(info.st_size),
            modified: Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9)
        )
    }

    /// Full paths of the real folders directly inside `path`.
    private static func children(of path: String) -> [String] {
        guard entry(path)?.isDirectory == true,
              let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return [] }
        return names.map { path + "/" + $0 }.filter { entry($0)?.isDirectory == true }
    }

    private static func stats(of path: String) -> FolderStats? {
        guard entry(path)?.isDirectory == true else { return nil }
        return FolderStats(folders: children(of: path).count, bytes: bytes(in: path))
    }

    private static func bytes(in path: String) -> Int64 {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return 0 }
        var total: Int64 = 0
        for name in names {
            let child = path + "/" + name
            guard let info = entry(child) else { continue }
            if info.isFile {
                total += info.size
            } else if info.isDirectory {
                total += bytes(in: child)
            }
        }
        return total
    }

    /// Nothing but folders, every one older than the cutoff. A file of any
    /// kind (.DS_Store included), a symlink, or a folder that can't be listed
    /// means no.
    private static func isEmptyTree(_ path: String, cutoff: Date) -> Bool {
        guard let info = entry(path), info.isDirectory, info.modified < cutoff,
              let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        return names.allSatisfy { isEmptyTree(path + "/" + $0, cutoff: cutoff) }
    }

    private static func removeBottomUp(_ path: String) -> Bool {
        // lstat right before listing narrows the window in which a folder swapped for a symlink could be followed; rmdir still removes only empty directories.
        guard entry(path)?.isDirectory == true,
              let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        var allGone = true
        for name in names {
            let child = path + "/" + name
            guard entry(child)?.isDirectory == true, removeBottomUp(child) else {
                allGone = false
                continue
            }
        }
        return allGone && rmdir(path) == 0
    }
}
