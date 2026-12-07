import Darwin
@testable import KoolsCore
import XCTest

/// Everything happens in a temporary home folder; the real ~/.claude is never touched.
final class AgentSessionsTests: XCTestCase {
    private var home: URL!
    private let fm = FileManager.default
    private let now = Date()
    private var old: Date { now.addingTimeInterval(-3 * 24 * 3600) }

    private var projects: URL { home.appendingPathComponent(".claude/projects", isDirectory: true) }

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appendingPathComponent("Agents Test \(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: projects, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Unreadable folders from the tests must be openable again to be deleted.
        if let walker = fm.enumerator(atPath: home.path) {
            for case let path as String in walker {
                chmod(home.appendingPathComponent(path).path, 0o755)
            }
        }
        try? fm.removeItem(at: home)
    }

    // MARK: Fixtures

    @discardableResult
    private func folder(_ relative: String) throws -> URL {
        let url = projects.appendingPathComponent(relative, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ relative: String, bytes: Int = 10) throws {
        let url = projects.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: bytes).write(to: url)
    }

    /// Ages every folder under the projects folder, deepest first.
    private func ageEverything(to date: Date? = nil) throws {
        let all = (fm.subpathsOfDirectory(atPathOrNil: projects.path) ?? []).sorted { $0.count > $1.count }
        for relative in all {
            let url = projects.appendingPathComponent(relative)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue,
               (try? fm.destinationOfSymbolicLink(atPath: url.path)) == nil {
                try fm.setAttributes([.modificationDate: date ?? old], ofItemAtPath: url.path)
            }
        }
    }

    private func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

    // MARK: Which folders are empty

    func testNestedEmptyTreeIsEmptyAndRemoved() throws {
        let tree = try folder("-demo-app/a/b/c")
        try folder("-demo-app/memory")
        try ageEverything()

        let summary = AgentSessions.summary(home: home, now: now)
        XCTAssertEqual(summary.emptyProjects.map(\.lastPathComponent), ["-demo-app"])
        XCTAssertEqual(AgentSessions.removeEmptyProjects(summary.emptyProjects, home: home, now: now), 1)
        XCTAssertFalse(exists(projects.appendingPathComponent("-demo-app")))
        XCTAssertFalse(exists(tree))
        XCTAssertTrue(exists(projects), "the projects folder itself stays")
    }

    func testAnyFileMakesTheWholeTreeNonEmpty() throws {
        try folder("with-ds-store"); try write("with-ds-store/.DS_Store", bytes: 1)
        try folder("with-memory/memory"); try write("with-memory/memory/notes.md")
        try write("with-transcript/session.jsonl")
        try folder("deep/a/b"); try write("deep/a/b/x.txt", bytes: 0)
        try folder("empty-one")
        try ageEverything()

        let summary = AgentSessions.summary(home: home, now: now)
        XCTAssertEqual(summary.emptyProjects.map(\.lastPathComponent), ["empty-one"])
        XCTAssertEqual(AgentSessions.removeEmptyProjects(summary.emptyProjects, home: home, now: now), 1)
        for name in ["with-ds-store/.DS_Store", "with-memory/memory/notes.md", "with-transcript/session.jsonl", "deep/a/b/x.txt"] {
            XCTAssertTrue(exists(projects.appendingPathComponent(name)), name)
        }
    }

    func testRecentFoldersAreLeftAlone() throws {
        try folder("fresh")
        try folder("old-parent/fresh-child")
        try ageEverything()
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: projects.appendingPathComponent("fresh").path)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: projects.appendingPathComponent("old-parent/fresh-child").path)

        XCTAssertTrue(AgentSessions.summary(home: home, now: now).emptyProjects.isEmpty)
    }

    func testSymlinksAreNeitherFollowedNorRemoved() throws {
        let outside = home.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 5000).write(to: outside.appendingPathComponent("keep.txt"))
        try folder("holds-link")
        try fm.createSymbolicLink(at: projects.appendingPathComponent("holds-link/link"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: projects.appendingPathComponent("is-link"), withDestinationURL: outside)
        try ageEverything()

        let summary = AgentSessions.summary(home: home, now: now)
        XCTAssertTrue(summary.emptyProjects.isEmpty, "a link inside, or a link as the project, never counts as empty")
        XCTAssertEqual(summary.claudeProjects, FolderStats(folders: 1, bytes: 0), "links add no folders and no bytes")
        XCTAssertEqual(AgentSessions.removeEmptyProjects(
            [projects.appendingPathComponent("holds-link"), projects.appendingPathComponent("is-link")], home: home, now: now), 0)
        XCTAssertTrue(exists(outside.appendingPathComponent("keep.txt")))
        XCTAssertNotNil(try? fm.destinationOfSymbolicLink(atPath: projects.appendingPathComponent("is-link").path))
    }

    func testUnreadableFolderIsNotEmpty() throws {
        try folder("locked/inner")
        try folder("fine")
        try ageEverything()
        chmod(projects.appendingPathComponent("locked").path, 0o000)

        let summary = AgentSessions.summary(home: home, now: now)
        XCTAssertEqual(summary.emptyProjects.map(\.lastPathComponent), ["fine"])
        XCTAssertEqual(AgentSessions.removeEmptyProjects([projects.appendingPathComponent("locked")], home: home, now: now), 0)
        XCTAssertTrue(exists(projects.appendingPathComponent("locked")))
    }

    func testAFileAddedAfterTheScanSurvives() throws {
        try folder("a/b"); try folder("c")
        try ageEverything()
        let scanned = AgentSessions.summary(home: home, now: now).emptyProjects
        XCTAssertEqual(Set(scanned.map(\.lastPathComponent)), ["a", "c"])

        try write("a/b/late.jsonl")
        XCTAssertEqual(AgentSessions.removeEmptyProjects(scanned, home: home, now: now), 1)
        XCTAssertTrue(exists(projects.appendingPathComponent("a/b/late.jsonl")))
        XCTAssertFalse(exists(projects.appendingPathComponent("c")))
    }

    func testAFolderThatBecameRecentSurvives() throws {
        try folder("a")
        try ageEverything()
        let scanned = AgentSessions.summary(home: home, now: now).emptyProjects
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: projects.appendingPathComponent("a").path)
        XCTAssertEqual(AgentSessions.removeEmptyProjects(scanned, home: home, now: now), 0)
        XCTAssertTrue(exists(projects.appendingPathComponent("a")))
    }

    func testRemovalIsConfinedToDirectChildrenOfProjects() throws {
        try folder("keep/nested")
        let sibling = home.appendingPathComponent(".claude/other", isDirectory: true)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        try ageEverything()
        let homeURL: URL = home
        for url in [projects, sibling, homeURL, projects.appendingPathComponent("keep/nested"),
                    projects.appendingPathComponent("keep/../../other")] {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.standardizedFileURL.path)
        }

        let refused = [projects, sibling, homeURL, projects.appendingPathComponent("keep/nested"),
                       projects.appendingPathComponent("keep/../../other"), URL(fileURLWithPath: "/")]
        XCTAssertEqual(AgentSessions.removeEmptyProjects(refused, home: home, now: now), 0)
        XCTAssertTrue(exists(sibling))
        XCTAssertTrue(exists(projects.appendingPathComponent("keep/nested")))
    }

    // MARK: Sizes

    func testSummaryCountsFoldersAndBytes() throws {
        try write("one/a.jsonl", bytes: 100)
        try write("one/memory/m.md", bytes: 250)
        try write("two/b.jsonl", bytes: 7)
        let scratch = home.appendingPathComponent(".t3/scratch", isDirectory: true)
        try fm.createDirectory(at: scratch.appendingPathComponent("s1"), withIntermediateDirectories: true)
        try fm.createDirectory(at: scratch.appendingPathComponent("s2"), withIntermediateDirectories: true)
        try Data(count: 40).write(to: scratch.appendingPathComponent("s1/f"))

        let summary = AgentSessions.summary(home: home, now: now)
        XCTAssertEqual(summary.claudeProjects, FolderStats(folders: 2, bytes: 357))
        XCTAssertEqual(summary.t3Scratch, FolderStats(folders: 2, bytes: 40))
        XCTAssertTrue(summary.emptyProjects.isEmpty)
    }

    func testMissingFoldersGiveNil() throws {
        let bare = fm.temporaryDirectory.appendingPathComponent("Bare \(UUID().uuidString)")
        try fm.createDirectory(at: bare, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: bare) }
        let summary = AgentSessions.summary(home: bare, now: now)
        XCTAssertNil(summary.claudeProjects)
        XCTAssertNil(summary.t3Scratch)
        XCTAssertTrue(summary.emptyProjects.isEmpty)
    }

    func testScratchIsOnlyEverCounted() throws {
        // There is no function that deletes scratch folders; this pins the intent.
        let scratch = home.appendingPathComponent(".t3/scratch/empty-one", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: scratch.path)
        XCTAssertTrue(AgentSessions.summary(home: home, now: now).emptyProjects.isEmpty)
        XCTAssertEqual(AgentSessions.removeEmptyProjects([scratch], home: home, now: now), 0)
        XCTAssertTrue(exists(scratch))
    }
}

private extension FileManager {
    func subpathsOfDirectory(atPathOrNil path: String) -> [String]? {
        try? subpathsOfDirectory(atPath: path)
    }
}
