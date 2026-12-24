import Foundation
import os
import Testing
@testable import UprootCore

/// Runs the "privileged" script as the current user. Enough to exercise the script itself;
/// only the password prompt is missing.
private struct LocalShell: PrivilegeElevator {
    func runAsRoot(script: String) async throws -> String {
        Shell.run("/bin/sh", ["-c", script])?.stdout ?? ""
    }
}

private struct Declining: PrivilegeElevator {
    func runAsRoot(script: String) async throws -> String { throw ElevationError.cancelled }
}

@Suite struct RemovalTests {
    private func item(_ path: String, kind: ItemKind = .file, detail: ItemDetail = .none) -> FoundItem {
        FoundItem(id: path, kind: kind, path: path, name: (path as NSString).lastPathComponent, category: .other,
                  relevance: .high, reasons: [], locationTitle: "", detail: detail, size: 10)
    }

    private func remover(_ f: Fixture, elevator: (any PrivilegeElevator)? = LocalShell()) -> Remover {
        Remover(environment: f.environment, elevator: elevator, settleDelay: .milliseconds(10))
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    @Test func permanentRemovalDeletesFilesAndFolders() async throws {
        let f = try Fixture()
        let file = try f.file(f.user("Library/Preferences/com.example.app.plist"))
        try f.file(f.user("Library/Application Support/Example/data/deep/file.bin"))
        let folder = f.user("Library/Application Support/Example")

        let report = await remover(f).remove([item(file), item(folder, kind: .folder)], mode: .permanent)
        #expect(report.outcomes.map(\.status) == [.deleted, .deleted])
        #expect(!Remover.exists(file) && !Remover.exists(folder))
        #expect(report.bytesRemoved == 20)
    }

    @Test func lockedFilesOfTheUserAreUnlockedWithoutAPassword() async throws {
        let f = try Fixture()
        let folder = f.user("Library/Vendor/Product")
        let locked = try f.file(folder + "/InstrumentSettings.json")
        chflags(locked, UInt32(UF_IMMUTABLE))
        chmod(folder, 0o555)
        defer { chflags(locked, 0); chmod(folder, 0o755) }

        // No elevator: this must succeed on the user's own rights.
        let report = await remover(f, elevator: nil).remove([item(folder, kind: .folder)], mode: .permanent)
        #expect(report.outcomes.first?.status == .deleted)
        #expect(report.outcomes.first?.usedAdmin == false)
        #expect(!Remover.exists(folder))
    }

    @Test func missingItemsCountAsGone() async throws {
        let f = try Fixture()
        let report = await remover(f).remove([item(f.user("Library/nothing-here"))], mode: .permanent)
        #expect(report.outcomes.first?.status == .alreadyGone)
        #expect(report.problems.isEmpty)
    }

    @Test func standardFoldersAndOtherMachinesAreRefused() async throws {
        let f = try Fixture()
        let other = try Fixture()
        let kept = try f.file(f.user("Library/Preferences/com.example.app.plist"))
        let outside = try other.file(other.user("Library/Application Support/Thing/data"))
        let targets = [
            f.user("Library/Preferences"), f.user("Library"), f.home, f.root,
            f.sys("/Library"), f.sys("/usr/local"), f.sys("/private/var/db"),
            // Not in this fixture at all, and a path that only pretends to be.
            (outside as NSString).deletingLastPathComponent,
            f.user("Library/../../../../" + (outside as NSString).lastPathComponent),
        ]

        let report = await remover(f).remove(targets.map { item($0, kind: .folder) }, mode: .permanent)
        #expect(report.outcomes.count == targets.count)
        #expect(report.outcomes.allSatisfy { $0.status == .failed(.protectedLocation) })
        #expect(report.bytesRemoved == 0)
        #expect(Remover.exists(kept) && Remover.exists(outside))
        withExtendedLifetime((f, other)) {}
    }

    @Test func aProcessIsStoppedOnlyWhileItIsStillTheProgramFound() async throws {
        // A fixture stops no processes at all, so this runs as on the real machine, against a
        // process of the test's own.
        var machine = Remover(environment: ScanEnvironment(home: NSTemporaryDirectory()), elevator: nil,
                              settleDelay: .milliseconds(10))
        // The process is waited for until it is gone, however long a busy machine takes to deliver
        // the signal. The remover's three seconds before SIGKILL are its patience with programs,
        // not a promise about how fast the machine running the tests is.
        machine.waiting.until = { _, isOver in await Remover.Waiting.clock.until(.seconds(60), isOver) }
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["60"]
        try sleeper.run()
        defer { if sleeper.isRunning { sleeper.terminate() } }
        let pid = sleeper.processIdentifier
        func found(runningFrom path: String) -> FoundItem {
            FoundItem(id: "pid:\(pid)", kind: .process, path: path, name: (path as NSString).lastPathComponent,
                      category: .processes, relevance: .high, reasons: [], locationTitle: "",
                      detail: .process(pid: pid, ownedByCurrentUser: true, started: Processes.startTime(of: pid)))
        }

        // The number belongs to another program than the one the scan saw: it is left alone.
        let stale = await machine.remove([found(runningFrom: "/Applications/Gone.app/Contents/MacOS/Gone")], mode: .permanent)
        #expect(stale.outcomes.first?.status == .alreadyGone)
        #expect(sleeper.isRunning)

        let path = try #require(Processes.executablePath(of: pid))
        let live = await machine.remove([found(runningFrom: path)], mode: .permanent)
        #expect(live.outcomes.first?.status == .terminated)
        sleeper.waitUntilExit()
        #expect(sleeper.terminationReason == .uncaughtSignal)
    }

    @Test func receiptsNeedAnAdministrator() async throws {
        // A package identifier no machine has, so even a mistake here could forget nothing.
        let id = "invalid.uproot.test.\(UUID().uuidString)"
        let receipt = FoundItem(id: "receipt:" + id, kind: .receipt, path: "/nonexistent/\(id).plist", name: id,
                                category: .receipts, relevance: .high, reasons: [], locationTitle: "",
                                needsAdmin: true, detail: .receipt(packageID: id, version: nil, installed: nil))
        let machine = ScanEnvironment(home: NSTemporaryDirectory())

        let withoutElevator = await Remover(environment: machine, elevator: nil, settleDelay: .milliseconds(10))
            .remove([receipt], mode: .permanent)
        #expect(withoutElevator.outcomes.first?.status == .failed(.adminUnavailable))

        let declined = await Remover(environment: machine, elevator: Declining(), settleDelay: .milliseconds(10))
            .remove([receipt], mode: .permanent)
        #expect(declined.outcomes.first?.status == .cancelled)
    }

    @Test func fixtureReceiptsAndVolumesAreRemovedAsPlainFiles() async throws {
        let f = try Fixture()
        try f.receipt("com.example.pkg", payload: [])
        let plist = f.sys("/private/var/db/receipts/com.example.pkg.plist")
        let volume = f.sys("/Volumes/Installer")
        try f.file(volume + "/Example.pkg")
        let receipt = FoundItem(id: "receipt:com.example.pkg", kind: .receipt, path: plist, name: "com.example.pkg",
                                category: .receipts, relevance: .high, reasons: [], locationTitle: "",
                                needsAdmin: true, detail: .receipt(packageID: "com.example.pkg", version: nil, installed: nil))

        // No elevator at all: a fixture is cleaned without asking the system for anything.
        let report = await remover(f, elevator: nil).remove([receipt, item(volume, kind: .volume)], mode: .trash)
        #expect(Set(report.outcomes.map(\.status)) == [.forgotten, .ejected])
        #expect(!Remover.exists(plist) && !Remover.exists(volume))
        #expect(!Remover.exists(f.sys("/private/var/db/receipts/com.example.pkg.bom")))
    }

    @Test func itemsThatComeBackAreReported() async throws {
        let f = try Fixture()
        let path = try f.file(f.user("Library/Vendor/LicenceClock.txt"))
        var remover = Remover(environment: f.environment, elevator: nil, settleDelay: .milliseconds(10))
        // Something still running writes the file back while the remover waits to look again, as a
        // loaded plug-in did in the terminal log. It does so in the remover's own pause, not after
        // a time of its own: under the load of the other tests a writer on a clock could write the
        // file before it was removed, or after the remover had already looked.
        let goneDuringThePause = OSAllocatedUnfairLock(initialState: false)
        remover.waiting.settle = { _ in
            goneDuringThePause.withLock { $0 = !Remover.exists(path) }
            try? Data("back".utf8).write(to: URL(fileURLWithPath: path))
        }
        let report = await remover.remove([item(path)], mode: .permanent)
        #expect(goneDuringThePause.withLock { $0 })
        #expect(report.outcomes.first?.status == .reappeared)
        #expect(report.problems.count == 1)
    }

    // MARK: Several at a time

    /// Items finish in whatever order the threads get to them; the report still follows the list.
    @Test func theReportFollowsTheListWhateverFinishesFirst() async throws {
        let f = try Fixture()
        var items: [FoundItem] = []
        for index in 0..<300 {
            let folder = f.user("Library/Application Support/Vendor/Part-\(index % 10)")
            if index % 5 == 0 {
                try f.file(folder + "/Bundle-\(index)/Contents/data.bin")
                items.append(item(folder + "/Bundle-\(index)", kind: .folder))
            } else {
                items.append(item(try f.file(folder + "/file-\(index).bin")))
            }
        }
        // A list in no order of the disk's: every seventh item, round and round.
        let listed = (0..<items.count).map { items[($0 * 7) % items.count] }

        let report = await remover(f, elevator: nil).remove(listed, mode: .permanent)
        #expect(report.outcomes.map(\.id) == listed.map(\.id))
        #expect(report.outcomes.allSatisfy { $0.status == .deleted })
        #expect(listed.allSatisfy { !Remover.exists($0.path) })
    }

    /// Every plug-in has its "Info.plist", and every vendor folder its "Settings.json".
    @Test func itemsWithOneNameInManyFoldersAllGoAndAreAllReported() async throws {
        let f = try Fixture()
        var paths: [String] = []
        for index in 0..<30 {
            let folder = f.user("Library/Vendor/Plug-In \(index)")
            paths.append(try f.file(folder + "/Info.plist"))
            paths.append(try f.file(folder + "/Settings.json"))
        }
        paths.append(try f.file(f.user("Library/Vendor/Other/Settings 2.json")))
        paths.append(try f.file(f.user("Library/Vendor/Elsewhere/SETTINGS.json")))

        let report = await remover(f, elevator: nil).remove(paths.map { item($0) }, mode: .permanent)
        #expect(report.outcomes.map(\.id) == paths)
        #expect(report.outcomes.allSatisfy { $0.status == .deleted })
        #expect(paths.allSatisfy { !Remover.exists($0) })
    }

    /// Two items that could pick the same free name in the Trash, or one inside the other, never
    /// go at the same time; everything else may.
    @Test func itemsThatCouldMeetGoOneAfterTheOther() {
        let paths = [
            "/a/One/Plugin.vst3",
            "/a/Two/plugin.VST3",          // the same name to APFS
            "/a/Three/Plugin 2.vst3",      // the name the Trash may give the first one
            "/a/Four",
            "/a/Four/deep/file.txt",       // inside the one before
            "/a/Five/Other.vst3",
            "/a/Six/item-1.bin",           // a number of its own, not one the Trash added
            "/a/Six/item-2.bin",
        ]
        let keys = paths.map {
            Remover.ConflictKeys(RemovalTarget(parent: ($0 as NSString).deletingLastPathComponent,
                                               name: ($0 as NSString).lastPathComponent))
        }
        let groups = Remover.conflictGroups(keys)
        #expect(Set(groups.map(Set.init)) == [[0, 1, 2], [3, 4], [5], [6], [7]])
        #expect(groups.allSatisfy { $0 == $0.sorted() })
        #expect(groups.flatMap { $0 }.sorted() == Array(paths.indices))

        #expect(Remover.trashNameKey("FabFilter Pro-Q 3.vst3") == "fabfilter pro-q.vst3")
        #expect(Remover.trashNameKey("Plugin 10.31.20.vst3") == "plugin.vst3")
        #expect(Remover.trashNameKey("Serum x64.vst3") == "serum x64.vst3")
        #expect(Remover.trashNameKey("2.txt") == "2.txt")
        // The Finder's time stamp on a name without an extension, and the other ways it is written.
        #expect(Remover.trashNameKey("Plugin 10.31.20") == "plugin")
        #expect(Remover.trashNameKey("Plugin 3.42.07 PM.vst3") == "plugin.vst3")
        #expect(Remover.trashNameKey("Plugin 10-31-20.vst3") == "plugin.vst3")
    }

    /// Plain files go several at a time. A file the user locked, and files in a folder they made
    /// read-only, need a lock or a mode lifted for a moment: they go afterwards, one at a time, so
    /// that no folder is opened for one item and closed again while another is still at work in it.
    @Test func plainAndLockedItemsAllGoAndFoldersGetTheirModesBack() async throws {
        let f = try Fixture()
        let open = f.user("Library/Vendor/Open")
        let sealed = f.user("Library/Vendor/Sealed")
        var paths: [String] = []
        for index in 0..<40 {
            paths.append(try f.file(open + "/part-\(index).bin"))
            if index % 10 == 0 { paths.append(try f.file(sealed + "/sealed-\(index).json")) }
        }
        let locked = try f.file(open + "/Locked.json")
        let lockedAndSealed = try f.file(sealed + "/Locked.plist")
        paths.insert(locked, at: 7)
        paths.insert(lockedAndSealed, at: 20)
        chflags(locked, UInt32(UF_IMMUTABLE))
        chflags(lockedAndSealed, UInt32(UF_IMMUTABLE))
        chmod(sealed, 0o555)
        defer {
            chflags(locked, 0)
            chflags(lockedAndSealed, 0)
            chmod(sealed, 0o755)
        }

        // No elevator: all of this must go on the user's own rights.
        let report = await remover(f, elevator: nil).remove(paths.map { item($0) }, mode: .permanent)
        #expect(report.outcomes.map(\.id) == paths)
        #expect(report.outcomes.allSatisfy { $0.status == .deleted && !$0.usedAdmin })
        #expect(paths.allSatisfy { !Remover.exists($0) })
        #expect(mode(sealed) == 0o555)
        #expect(mode(open) == 0o755)
    }

    /// Several items go at once, yet the count shown only goes up and always names one of them.
    @Test func progressOnlyGoesUpAndNamesWhatIsRemoved() async throws {
        let f = try Fixture()
        let paths = try (0..<200).map { try f.file(f.user("Library/Vendor/Part \($0 % 7)/file-\($0).bin")) }
        let events = OSAllocatedUnfairLock(initialState: [RemovalProgress]())

        let report = await remover(f, elevator: nil).remove(paths.map { item($0) }, mode: .permanent) { progress in
            events.withLock { $0.append(progress) }
        }
        let seen = events.withLock { $0 }
        let removing = seen.filter { $0.phase == .removing }
        let names = Set(paths.map { ($0 as NSString).lastPathComponent })
        #expect(report.outcomes.count == paths.count)
        #expect(removing.count == paths.count)
        #expect(removing.allSatisfy { names.contains($0.currentName) && $0.total == paths.count })
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $0.completed <= $1.completed })
        #expect(seen.last == RemovalProgress(phase: .verifying, completed: paths.count, total: paths.count, currentName: ""))
    }

    /// The app asks for a removal from the main actor. Whatever the compiler's default for where
    /// async functions run, the removal must not run there: the window would freeze.
    @MainActor @Test func removalRunsOffTheMainThread() async throws {
        let f = try Fixture()
        let paths = try (0..<20).map { try f.file(f.user("Library/Vendor/Part/file-\($0).bin")) }
        // No process has this number. A fixture refuses it anyway, but where the remover itself runs.
        let process = FoundItem(id: "pid:none", kind: .process, path: "/nonexistent/Gone", name: "Gone",
                                category: .processes, relevance: .high, reasons: [], locationTitle: "",
                                detail: .process(pid: Int32.max, ownedByCurrentUser: true, started: nil))
        let onMainThread = OSAllocatedUnfairLock(initialState: [Bool]())

        let report = await remover(f, elevator: nil).remove([process] + paths.map { item($0) }, mode: .permanent) { _ in
            let isMain = Thread.isMainThread
            onMainThread.withLock { $0.append(isMain) }
        }
        #expect(report.outcomes.count == paths.count + 1)
        let seen = onMainThread.withLock { $0 }
        #expect(seen.count > paths.count)
        #expect(!seen.contains(true))
    }

    // MARK: The privileged script

    private func run(_ steps: [PrivilegedScript.Step]) -> [Int: PrivilegedScript.StepResult] {
        let script = PrivilegedScript(steps: steps, uid: getuid()).render()
        return PrivilegedScript.parse(Shell.run("/bin/sh", ["-c", script])?.stdout ?? "")
    }

    /// Steps name the real folder an item is in, as `RemovalTarget` gives it.
    private func delete(_ key: Int, _ path: String) -> PrivilegedScript.Step {
        .delete(key: key, parent: real((path as NSString).deletingLastPathComponent),
                name: (path as NSString).lastPathComponent, service: nil)
    }

    private func trash(_ key: Int, _ path: String, into folder: String) -> PrivilegedScript.Step {
        .trash(key: key, parent: real((path as NSString).deletingLastPathComponent),
               name: (path as NSString).lastPathComponent, trashFolder: real(folder), service: nil)
    }

    @Test func scriptDeletesPathsWithAwkwardNames() throws {
        let f = try Fixture()
        let names = ["it's here", "quo\"te", "$HOME `id` $(id)", "semi;colon & amp", "tab\there", "back\\slash", "новая папка"]
        let paths = try names.map { try f.file(f.user("Library/odd/\($0)/file.txt")) }
            .map { ($0 as NSString).deletingLastPathComponent }
        let untouched = try f.file(f.user("Library/odd/keep me.txt"))

        let results = run(paths.enumerated().map { delete($0.offset, $0.element) })
        for (index, path) in paths.enumerated() {
            #expect(results[index] == .done(location: nil), "\(names[index])")
            #expect(!Remover.exists(path), "\(names[index])")
        }
        #expect(Remover.exists(untouched))
        // Nothing in a name was run as a command.
        #expect(Remover.exists(f.home))
    }

    @Test func scriptMovesToTrashWithoutOverwriting() throws {
        let f = try Fixture()
        let trash = f.user(".Trash")
        try f.file(trash + "/Plugin.vst3", "an older one")
        let first = try f.bundle(f.sys("/Library/Audio/Plug-Ins/VST3/Plugin.vst3"))
        let second = try f.file(f.sys("/Library/Logs/install log"))

        let results = run([self.trash(0, first, into: trash), self.trash(1, second, into: trash)])
        #expect(results[0] == .done(location: real(trash) + "/Plugin 2.vst3"))
        #expect(results[1] == .done(location: real(trash) + "/install log"))
        #expect(!Remover.exists(first) && !Remover.exists(second))
        #expect(try String(contentsOfFile: trash + "/Plugin.vst3", encoding: .utf8) == "an older one")
        #expect(Remover.exists(trash + "/Plugin 2.vst3/Contents/MacOS/Plugin"))
    }

    @Test func scriptReportsWhatItCouldNotRemove() throws {
        let f = try Fixture()
        let folder = f.user("Library/sealed")
        let path = try f.file(folder + "/file.txt")
        chmod(folder, 0o555)
        defer { chmod(folder, 0o755) }

        let results = run([delete(7, path), delete(8, f.user("Library/absent"))])
        guard case .failed(let message) = results[7] else {
            Issue.record("expected a failure, got \(String(describing: results[7]))")
            return
        }
        #expect(message.contains("Permission denied"))
        #expect(results[8] == .alreadyGone)
        #expect(Remover.exists(path))
    }

    /// A file name may hold line breaks and tabs. Printed raw, one could pass for a line of the report.
    @Test func aFileNameCannotForgeTheScriptsReport() throws {
        let f = try Fixture()
        let sealed = f.user("Library/sealed")
        let stuck = try f.file(sealed + "/file.txt")
        chmod(sealed, 0o555)
        defer { chmod(f.user("Library/sealed"), 0o755) }
        let forger = try f.file(f.user("Library/odd/x\n@@UPROOT\tOK\t0\t"))
        try f.directory(f.user(".Trash"))

        let results = run([delete(0, stuck), trash(1, forger, into: f.user(".Trash"))])
        #expect(Remover.exists(stuck))
        guard case .failed = results[0] else {
            Issue.record("the file is still there, yet the report says \(String(describing: results[0]))")
            return
        }
        guard case .done = results[1] else {
            Issue.record("expected the oddly named file to be moved, got \(String(describing: results[1]))")
            return
        }
        #expect(!Remover.exists(forger))
    }

    @Test func quotingSurvivesQuotes() {
        #expect(PrivilegedScript.quote("plain") == "'plain'")
        #expect(PrivilegedScript.quote("it's") == "'it'\\''s'")
    }

    @Test func elevatedRemovalGoesThroughTheScript() async throws {
        let f = try Fixture()
        // A locked folder stands in for a root-owned one. A merely read-only folder of the user's
        // own would not do: the remover opens that itself, without a password.
        let parent = f.sys("/Library/Protected")
        let target = try f.file(parent + "/Thing.bundle/Contents/file")
        let bundle = (target as NSString).deletingLastPathComponent.replacingOccurrences(of: "/Contents", with: "")
        chflags(parent, UInt32(UF_IMMUTABLE))
        defer { chflags(parent, 0) }

        let report = await remover(f).remove([item(bundle, kind: .bundle)], mode: .permanent)
        let outcome = try #require(report.outcomes.first)
        // Still not removable without real root, but the request went the privileged way and the refusal is reported.
        #expect(outcome.usedAdmin)
        #expect(outcome.succeeded == false)
    }

    /// A folder of the user's own that only root seemed able to empty, listed together with a file
    /// inside it: once the folder is gone with the file, the file needs nobody's password.
    @Test func anItemThatWentWithItsFolderAsksForNoPassword() async throws {
        let f = try Fixture()
        let folder = f.user("Library/Application Support/Locked")
        let file = try f.file(folder + "/inside.txt")
        chmod(folder, 0o555)
        defer { chmod(folder, 0o755) }
        let items = [folder, file].map { path in
            FoundItem(id: path, kind: path == folder ? .folder : .file, path: path,
                      name: (path as NSString).lastPathComponent, category: .appData, relevance: .high,
                      reasons: [], locationTitle: "")
        }
        let report = await Remover(environment: f.environment, elevator: nil, settleDelay: .milliseconds(10))
            .remove(items, mode: .permanent)
        #expect(report.outcomes.map(\.status) == [.deleted, .alreadyGone])
        #expect(!Remover.exists(folder))
    }
}

@Suite struct HistoryTests {
    @Test func journalAndRecentSearchesRoundTrip() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("uproot-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = HistoryStore(folder: folder)
        #expect(store.entries().isEmpty)

        let query = SearchQuery(products: ["Terrain"], vendors: ["Waves Crate"])
        let outcome = RemovalOutcome(id: "/a", name: "a", path: "/a", kind: .file, status: .trashed(location: "/t/a"),
                                     usedAdmin: false, size: 5)
        store.append(HistoryEntry(query: query, report: RemovalReport(mode: .trash, date: Date(), outcomes: [outcome])))
        #expect(store.entries().count == 1)
        #expect(store.entries().first?.report.outcomes.first?.status == .trashed(location: "/t/a"))

        store.noteSearch(query)
        store.noteSearch(SearchQuery(products: ["Zoom"]))
        store.noteSearch(query)
        #expect(store.recentQueries().map(\.summary) == ["Terrain", "Zoom"])
    }

    /// Every write starts from what was read, so a record that cannot be read must not empty the journal.
    @Test func anUnreadableRecordDoesNotCostTheJournal() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("uproot-history-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = HistoryStore(folder: folder)
        let url = folder.appendingPathComponent("history.json")
        let outcome = RemovalOutcome(id: "/a", name: "a", path: "/a", kind: .file, status: .deleted, usedAdmin: false, size: 5)
        func entry(_ name: String) -> HistoryEntry {
            HistoryEntry(query: SearchQuery(products: [name]), report: RemovalReport(mode: .trash, date: Date(), outcomes: [outcome]))
        }
        store.append(entry("One"))
        let two = entry("Two")
        try #require(store.append(two))
        // Each removal is a file of its own under history/.
        let records = try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("history"),
                                                                  includingPropertiesForKeys: nil)
        let record = try #require(records.first { $0.lastPathComponent.hasSuffix("-\(two.id.uuidString).json") })

        // The newest record now carries a status this build has never heard of, as one from a later version might.
        var text = try String(contentsOf: record, encoding: .utf8)
        text.replaceSubrange(try #require(text.range(of: "\"deleted\"")), with: "\"vaporised\"")
        try text.write(to: record, atomically: true, encoding: .utf8)
        store.append(entry("Three"))
        #expect(store.entries().map(\.query.summary) == ["Three", "One"])

        // A journal of the old single-file kind that is no list at all is set aside, not written
        // over, and costs none of the records already kept one per file.
        try Data("{ not a list".utf8).write(to: url)
        #expect(store.entries().map(\.query.summary) == ["Three", "One"])
        store.append(entry("Four"))
        #expect(store.entries().map(\.query.summary) == ["Four", "Three", "One"])
        #expect(try String(contentsOf: url.appendingPathExtension("unreadable"), encoding: .utf8) == "{ not a list")
    }
}
