import Foundation
import Testing
@testable import UprootCore

/// Exercises process and file system boundaries with local tools and throwaway trees.
@Suite struct RobustnessTests {
    /// Both streams exceed the pipe capacity. Stopping either reader at the limit would stall the tool.
    @Test func aChattyToolFinishesWithEachOutputLimitedSeparately() throws {
        let script = """
        /usr/bin/yes out | /usr/bin/head -c 1048576 || exit 1
        /usr/bin/yes err | /usr/bin/head -c 1048576 >&2
        """
        let output = try #require(Shell.run("/bin/sh", ["-c", script], timeout: 5, outputLimit: 4097))
        #expect(output.succeeded)
        #expect(output.stdout == String(repeating: "out\n", count: 1024) + "o")
        #expect(output.stderr == String(repeating: "err\n", count: 1024) + "e")
    }

    /// A stuck tool must not keep the scanner waiting indefinitely.
    @Test func theWatchdogKillsAToolThatOutlivesItsTimeout() throws {
        let output = try #require(Shell.run("/bin/sleep", ["5"], timeout: 0.1))
        #expect(output.status == SIGKILL)
    }

    /// A literal replacement character is a valid name, but a broken byte must never turn into one.
    @Test func directoryEntryNamesMustDecodeWithoutLoss() {
        let invalid: [UInt8] = [0x66, 0xFF, 0x6F]
        #expect(invalid.withUnsafeBufferPointer(HitCollector.decodeName) == nil)
        for name in ["Настройки", "f\u{FFFD}o"] {
            #expect(Array(name.utf8).withUnsafeBufferPointer(HitCollector.decodeName) == name)
        }
    }

    /// Uses the scanner's normal callbacks so a skipped directory also reaches its unreadable count.
    private func collector(for f: Fixture) -> HitCollector {
        let query = SearchQuery(products: ["Gadget"])
        let layout = ScanLayout(environment: f.environment, options: query.options)
        return HitCollector(terms: query.termSet(), layout: layout, placement: PlacementResolver(environment: f.environment),
                            options: query.options, excludes: [])
    }

    /// Feed raw bytes to the visitor because a local file system may reject such a directory name.
    @Test func invalidUTF8DirectoriesAreNeitherMatchedNorOpened() throws {
        let f = try Fixture()
        let collector = collector(for: f)
        let parent = WalkDirectory(path: f.home, remainingDepth: .max)
        var scratch = [UInt8]()
        for prefix in ["Gadget", "other"] {
            let bytes = Array(prefix.utf8) + [0xFF]
            let child = bytes.withUnsafeBufferPointer {
                collector.visit(parent: parent, name: $0, type: .directory, scratch: &scratch)
            }
            #expect(child == nil)
        }
        #expect(collector.hits.isEmpty)
    }

    /// Even a link back to the original directory has the expected inode if the walker follows it.
    @Test(arguments: [true, false])
    func aChildReplacedAfterReadingItsParentIsSkipped(bySymbolicLink: Bool) throws {
        let f = try Fixture()
        let root = f.sys("/tree")
        let child = root + "/child"
        let original = f.sys("/original")
        let replacement = f.sys("/replacement")
        try f.file(child + "/Gadget")
        try f.file(replacement + "/Gadget")
        let collector = collector(for: f)
        let walker = ParallelWalker(threadCount: 1, visit: { parent, bytes, type, scratch in
            let next = collector.visit(parent: parent, name: bytes, type: type, scratch: &scratch)
            // Swap the entry before the worker opens it, without relying on thread timing.
            if next?.path == child {
                #expect(rename(child, original) == 0)
                if bySymbolicLink {
                    #expect(symlink(original, child) == 0)
                } else {
                    #expect(rename(replacement, child) == 0)
                }
            }
            return next
        }, onUnreadable: collector.noteUnreadable)
        walker.run(roots: [WalkDirectory(path: root, remainingDepth: .max)])
        #expect(walker.snapshot.entriesVisited == 1)
        #expect(collector.hits.isEmpty)
        #expect(collector.unreadable.sample == [child])
        #expect(collector.unreadable.count == 1)
    }

    /// A configured root may itself be a link, as /tmp is on macOS.
    @Test func aLinkedRootStillVisitsEveryEntryInAnOrdinaryTree() throws {
        let f = try Fixture()
        let tree = f.sys("/tree")
        let root = f.sys("/link")
        try f.file(tree + "/first/nested/Gadget")
        try f.file(tree + "/second/other")
        try f.file(tree + "/loose")
        try FileManager.default.createSymbolicLink(atPath: root, withDestinationPath: tree)
        let collector = collector(for: f)
        let walker = ParallelWalker(visit: collector.visit, onUnreadable: collector.noteUnreadable)
        walker.run(roots: [WalkDirectory(path: root, remainingDepth: .max)])
        #expect(walker.snapshot.entriesVisited == 6)
        #expect(collector.hits[root + "/first/nested/Gadget"] != nil)
        #expect(collector.unreadable.count == 0)
    }

    /// Simulate queued children on a volume whose directory entries do not report inode numbers.
    @Test func aZeroInodeAllowsADirectoryButStillRefusesALink() throws {
        let f = try Fixture()
        let tree = f.sys("/tree")
        let link = f.sys("/link")
        try f.file(tree + "/Gadget")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: tree)
        let collector = collector(for: f)
        let walker = ParallelWalker(visit: collector.visit, onUnreadable: collector.noteUnreadable)
        walker.run(roots: [WalkDirectory(path: tree, remainingDepth: 0, expectedInode: 0),
                           WalkDirectory(path: link, remainingDepth: 0, expectedInode: 0)])
        #expect(walker.snapshot.entriesVisited == 1)
        #expect(collector.hits[tree + "/Gadget"] != nil)
        #expect(collector.unreadable.sample == [link])
    }
}
