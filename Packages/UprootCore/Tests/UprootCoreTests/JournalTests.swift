import Foundation
import Testing
@testable import UprootCore

/// Exercises journal updates and restores without using the account's real Trash.
@Suite struct JournalTests {
    private func entry(_ outcomes: [RemovalOutcome] = []) -> HistoryEntry {
        HistoryEntry(query: SearchQuery(products: ["Terrain"]),
                     report: RemovalReport(mode: .trash, date: Date(), outcomes: outcomes))
    }

    /// Foundation can shorten /private/var to /var again. Use the same physical root as the launcher.
    private struct TrashFixture {
        let tree: Fixture
        let environment: ScanEnvironment

        init() throws {
            tree = try Fixture()
            let resolved = try #require(realpath(tree.root, nil))
            defer { free(resolved) }
            let root = String(cString: resolved)
            environment = ScanEnvironment(systemRoot: root, home: root + "/Users/tester")
        }

        func user(_ path: String) -> String { environment.home + "/" + path }
    }

    /// Make a real file and record its identity, even when testing a forged location.
    private func trashed(_ f: TrashFixture, at path: String? = nil) throws -> RemovalOutcome {
        let location = try f.tree.file(path ?? f.user(".Trash/Terrain"), "original")
        let destination = f.user("Library/Caches/Terrain/data")
        let stamp = try #require(TrashStamp(path: location))
        return RemovalOutcome(id: destination, name: "data", path: destination, kind: .file,
                              status: .trashed(location: location), usedAdmin: false, trashStamp: stamp)
    }

    /// The button and the move must agree. Neither may disturb the source on refusal.
    private func expectRefusal(_ reason: TrashRestore.Refusal, _ outcome: RemovalOutcome, in f: TrashFixture) {
        let original: TrashStamp?
        if case .trashed(let location?) = outcome.status {
            original = TrashStamp(path: location)
        } else {
            original = nil
        }
        #expect(!TrashRestore.canPutBack(outcome, environment: f.environment))
        #expect(throws: reason) {
            try TrashRestore.putBack(outcome, environment: f.environment)
        }
        if case .trashed(let location?) = outcome.status {
            #expect(TrashStamp(path: location) == original)
        }
    }

    @Test func aRecordedItemReturnsToItsMissingParent() throws {
        let f = try TrashFixture()
        let store = HistoryStore(folder: URL(fileURLWithPath: f.environment.sys("/.uproot")))
        var original = try trashed(f)
        original.status = .trashed(location: f.user(".Trash//./Terrain"))
        original.path = f.user("Library/./Caches//Terrain/data")
        #expect(store.append(entry([original])))
        let outcome = try #require(store.entries().first?.report.outcomes.first)
        #expect(TrashRestore.canPutBack(outcome, environment: f.environment))
        #expect(!Remover.exists(f.user("Library/Caches")))
        try TrashRestore.putBack(outcome, environment: f.environment)
        #expect(TrashStamp(path: f.user("Library/Caches/Terrain/data")) == original.trashStamp)
        #expect(!Remover.exists(f.user(".Trash/Terrain")))
    }

    /// Editing the journal must not turn a document or a nested file into a Trash item.
    @Test func aForgedLocationCannotMoveADocument() throws {
        let f = try TrashFixture()
        let fakeVolume = f.environment.sys("/Volumes/Fake/.Trashes/\(f.environment.uid)/report")
        for location in [f.user("Documents/report"), f.user(".Trash/Folder/report"),
                         f.user(".TrashOther/report"), fakeVolume] {
            var outcome = try trashed(f, at: location)
            outcome.path = f.user("Public/Drop Box/report")
            expectRefusal(.outsideTrash, outcome, in: f)
            #expect(!Remover.exists(outcome.path))
        }
    }

    @Test func onlyTrashOutcomesWithALocationCanRestore() throws {
        let f = try TrashFixture()
        var outcome = try trashed(f)
        for status in [RemovalOutcome.Status.deleted, .trashed(location: nil), .trashed(location: "")] {
            outcome.status = status
            expectRefusal(.outsideTrash, outcome, in: f)
        }
    }

    @Test func protectedFoldersAndTheirSystemDataRejectRestores() throws {
        let f = try TrashFixture()
        var outcome = try trashed(f)
        for path in [f.user("library//./Preferences/"), f.user("Library//MAIL/Inbox/item"),
                     f.user("Library/../other"), "relative", f.user("Library/Mail\0other")] {
            outcome.path = path
            expectRefusal(.protectedDestination, outcome, in: f)
        }
        outcome.path = f.user("Library/Mailings/item")
        #expect(TrashRestore.canPutBack(outcome, environment: f.environment))
    }

    /// The original stays on disk under another name so its inode cannot be reused.
    @Test func aReplacementWithTheSameTrashNameIsRefused() throws {
        let f = try TrashFixture()
        let outcome = try trashed(f)
        let location = f.user(".Trash/Terrain")
        try FileManager.default.moveItem(atPath: location, toPath: location + " saved")
        try f.tree.file(location, "replacement")
        #expect(TrashStamp(path: location) != outcome.trashStamp)
        expectRefusal(.changedItem, outcome, in: f)
        #expect(try String(contentsOfFile: location, encoding: .utf8) == "replacement")
    }

    /// Older reports still decode but they cannot identify the item in the Trash.
    @Test func oldRecordsWithoutAStampCannotRestore() throws {
        let f = try TrashFixture()
        var outcome = try trashed(f)
        outcome.trashStamp = nil
        let data = try JSONEncoder().encode(outcome)
        #expect(!String(decoding: data, as: UTF8.self).contains("trashStamp"))
        let decoded = try JSONDecoder().decode(RemovalOutcome.self, from: data)
        expectRefusal(.missingStamp, decoded, in: f)
    }

    @Test func administratorMovesRequireManualRestore() throws {
        let f = try TrashFixture()
        var outcome = try trashed(f)
        outcome.usedAdmin = true
        expectRefusal(.usedAdministrator, outcome, in: f)
    }

    @Test func linkedTrashIsRefused() throws {
        let f = try TrashFixture()
        try f.tree.directory(f.user("Documents"))
        try FileManager.default.createSymbolicLink(atPath: f.user(".Trash"), withDestinationPath: f.user("Documents"))
        let outcome = try trashed(f)
        expectRefusal(.outsideTrash, outcome, in: f)
        #expect(Remover.exists(f.user("Documents/Terrain")))
    }

    @Test func aLinkedAncestorCannotRedirectMissingFolders() throws {
        let f = try TrashFixture()
        let outcome = try trashed(f)
        try f.tree.directory(f.user("Library/Mail"))
        try FileManager.default.createSymbolicLink(atPath: f.user("Library/Caches"),
                                                   withDestinationPath: f.user("Library/Mail"))
        expectRefusal(.protectedDestination, outcome, in: f)
        #expect(!Remover.exists(f.user("Library/Mail/Terrain")))
    }

    @Test func aDanglingLinkOccupiesTheDestination() throws {
        let f = try TrashFixture()
        var outcome = try trashed(f)
        outcome.path = f.user("occupied")
        try FileManager.default.createSymbolicLink(atPath: outcome.path, withDestinationPath: f.user("missing"))
        expectRefusal(.occupiedDestination, outcome, in: f)
    }

    // MARK: Disk failures and concurrent writers

    @Test func aFileInPlaceOfTheJournalFolderPreventsSaving() throws {
        let f = try Fixture()
        let folder = try f.file(f.sys("/.uproot"))
        let store = HistoryStore(folder: URL(fileURLWithPath: folder))
        let record = entry()
        #expect(!store.append(record))
        #expect(!store.replace(record))
        #expect(!store.noteSearch(record.query))
        try FileManager.default.moveItem(atPath: folder, toPath: folder + "-saved")
        #expect(store.append(record))
        #expect(store.entries().map(\.id) == [record.id])
    }

    /// An atomic write could replace a read-protected journal left by an earlier build.
    @Test func anUnreadableJournalIsNeverOverwritten() throws {
        let f = try Fixture()
        let store = HistoryStore(folder: URL(fileURLWithPath: f.root))
        let file = f.sys("/history.json")
        let record = entry()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let original = try encoder.encode([record])
        try original.write(to: URL(fileURLWithPath: file))
        try #require(chmod(file, 0) == 0)
        defer { chmod(file, 0o600) }
        #expect(!store.append(entry()))
        #expect(!store.replace(record))
        #expect(!store.clearEntries())
        try #require(chmod(file, 0o600) == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == original)
        #expect(store.entries().map(\.id) == [record.id])
    }

    /// A damaged legacy file cannot displace records already saved in separate files.
    @Test func successiveDamagedJournalsAreBothKept() throws {
        let f = try Fixture()
        let store = HistoryStore(folder: URL(fileURLWithPath: f.root))
        let records = [entry(), entry()]
        for (text, record) in zip(["first", "second"], records) {
            try f.file(f.sys("/history.json"), text)
            #expect(store.append(record))
        }
        let copies = try FileManager.default.contentsOfDirectory(atPath: f.root)
            .filter { $0.hasPrefix("history.json.unreadable") }
        let contents = try copies.map { try String(contentsOfFile: f.sys("/" + $0), encoding: .utf8) }
        #expect(contents.sorted() == ["first", "second"])
        let saved = store.entries()
        #expect(saved.count == 2)
        #expect(Set(saved.map(\.id)) == Set(records.map(\.id)))
    }

    /// Use a sparse file to exercise the size limit without allocating a large buffer.
    @Test func anOversizedJournalIsSetAside() throws {
        let f = try Fixture()
        let store = HistoryStore(folder: URL(fileURLWithPath: f.root))
        let path = try f.file(f.sys("/history.json"))
        let size: off_t = 256 * 1024 * 1024 + 1
        try #require(truncate(path, size) == 0)
        #expect(store.append(entry()))
        var info = stat()
        try #require(lstat(path + ".unreadable", &info) == 0)
        #expect(info.st_size == size)
        #expect(store.entries().count == 1)
    }

    /// Separate copies of the app can finish a removal at the same time during a relaunch.
    @Test func concurrentAppendsKeepEveryEntry() throws {
        let f = try Fixture()
        let folder = URL(fileURLWithPath: f.sys("/.uproot"))
        let records = (0..<20).map { _ in entry() }
        DispatchQueue.concurrentPerform(iterations: records.count) { index in
            #expect(HistoryStore(folder: folder).append(records[index]))
        }
        let saved = HistoryStore(folder: folder).entries()
        #expect(saved.count == records.count)
        #expect(Set(saved.map(\.id)) == Set(records.map(\.id)))
    }
}
