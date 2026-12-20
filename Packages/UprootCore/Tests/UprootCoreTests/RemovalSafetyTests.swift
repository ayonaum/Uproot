import Foundation
import Testing
@testable import UprootCore

/// Runs the "privileged" script as the current user; only the password prompt is missing.
private struct UserShell: PrivilegeElevator {
    func runAsRoot(script: String) async throws -> String {
        Shell.run("/bin/sh", ["-c", script])?.stdout ?? ""
    }
}

/// Any request for administrator rights ends as a dismissed prompt.
private struct Declined: PrivilegeElevator {
    func runAsRoot(script: String) async throws -> String { throw ElevationError.cancelled }
}

/// The disk the security audit of 19.12.2026 attacked, attacked again: each test here was an
/// experiment that removed or moved what it must not, and now has to show the safe outcome.
@Suite(.serialized) struct RemovalSafetyTests {
    private func item(_ path: String, kind: ItemKind = .folder) -> FoundItem {
        FoundItem(id: path, kind: kind, path: path, name: (path as NSString).lastPathComponent, category: .other,
                  relevance: .high, reasons: [], locationTitle: "", size: 10)
    }

    private func run(_ steps: [PrivilegedScript.Step]) -> [Int: PrivilegedScript.StepResult] {
        let script = PrivilegedScript(steps: steps, uid: getuid()).render()
        return PrivilegedScript.parse(Shell.run("/bin/sh", ["-c", script])?.stdout ?? "")
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & 0o7777 : 0
    }

    // MARK: Spelling (V-04)

    /// "Preferences/", "Library//Preferences" and "library/preferences" are all ~/Library/Preferences
    /// to APFS; each of them used to delete the folder where only the exact spelling was refused.
    @Test func aProtectedFolderIsRefusedHoweverItIsWritten() async throws {
        let spellings: [(String, (Fixture) throws -> String)] = [
            ("exact", { $0.user("Library/Preferences") }),
            ("trailing slash", { $0.user("Library/Preferences/") }),
            ("dot", { $0.user("Library/./Preferences") }),
            ("double slash", { $0.user("Library//Preferences") }),
            ("other case", { $0.home + "/library/preferences" }),
            ("through a link", { f in
                try FileManager.default.createSymbolicLink(atPath: f.user("Shortcut"), withDestinationPath: f.user("Library"))
                return f.user("Shortcut/Preferences")
            }),
        ]
        for (label, spell) in spellings {
            let f = try Fixture()
            let kept = try f.file(f.user("Library/Preferences/com.example.app.plist"))
            let path = try spell(f)
            let report = await Remover(environment: f.environment, elevator: nil, settleDelay: .milliseconds(10))
                .remove([item(path)], mode: .permanent)
            #expect(report.outcomes.first?.status == .failed(.protectedLocation), "\(label)")
            #expect(Remover.exists(kept), "\(label)")
        }
    }

    // MARK: The parent swapped while the prompt is open (V-01)

    /// A program makes its own folder read-only so that removing what is inside "needs an
    /// administrator", then swaps the folder for a link to /Library while the password prompt is
    /// open. Root used to follow the link and delete /Library/LaunchDaemons, lifting its locks.
    @Test func rootDoesNotFollowAFolderSwappedForALink() throws {
        let f = try Fixture()
        let systemFile = try f.file(f.sys("/Library/LaunchDaemons/com.vendor.important.plist"))
        try f.file(f.user("Library/Application Support/EvilVendor/LaunchDaemons/settings.json"))
        let evil = real(f.user("Library/Application Support/EvilVendor"))
        let steps: [PrivilegedScript.Step] = [
            .delete(key: 0, parent: evil, name: "LaunchDaemons", service: nil),
            .trash(key: 1, parent: evil, name: "LaunchDaemons", trashFolder: try trashFolder(f), service: nil),
        ]

        // The prompt is open: the folder the remover checked becomes a link to /Library.
        try FileManager.default.removeItem(atPath: evil)
        try FileManager.default.createSymbolicLink(atPath: evil, withDestinationPath: f.sys("/Library"))

        let results = run(steps)
        #expect(results[0] == .locationChanged)
        #expect(results[1] == .locationChanged)
        #expect(Remover.exists(systemFile))
    }

    /// The same folder, left in place: the user's own read-only folder is opened by the app
    /// itself, so root is never asked to work inside a folder the user controls.
    @Test func aReadOnlyFolderOfTheUsersOwnNeedsNoPassword() async throws {
        let f = try Fixture()
        let evil = f.user("Library/Application Support/EvilVendor")
        let found = evil + "/LaunchDaemons"
        try f.file(found + "/settings.json")
        chmod(evil, 0o555)
        defer { chmod(evil, 0o755) }

        // Declined: a request for root would show up as `.cancelled`.
        let report = await Remover(environment: f.environment, elevator: Declined(), settleDelay: .milliseconds(10))
            .remove([item(found)], mode: .permanent)
        #expect(report.outcomes.first?.status == .deleted)
        #expect(report.outcomes.first?.usedAdmin == false)
        #expect(!Remover.exists(found))
        #expect(mode(evil) == 0o555)
    }

    // MARK: The Trash (V-03, V-02)

    /// A Trash that is a link to /Library/LaunchDaemons used to receive the item, with the report
    /// saying "in the Trash".
    @Test func aTrashThatIsALinkReceivesNothing() throws {
        let f = try Fixture()
        let rootFolder = f.sys("/Library/LaunchDaemons")
        try f.directory(rootFolder)
        let payload = try f.file(f.user("Evil/com.evil.daemon.plist"))
        let trash = real(f.home) + "/.Trash"
        try FileManager.default.createSymbolicLink(atPath: trash, withDestinationPath: rootFolder)

        let results = run([.trash(key: 0, parent: real(f.user("Evil")), name: "com.evil.daemon.plist", trashFolder: trash,
                                  service: nil)])
        #expect(results[0] == .locationChanged)
        #expect(Remover.exists(payload))
        #expect(!Remover.exists(rootFolder + "/com.evil.daemon.plist"))
    }

    /// `chown` follows a hard link to the file itself: handing the moved tree to the user handed
    /// them any file of root's that a program had linked into it. Nothing moved changes owner now.
    @Test func theScriptChangesNoOwner() {
        let script = PrivilegedScript(steps: [], uid: 501).render()
        #expect(!script.contains("chown"))
        // Only the user's own locks are lifted; "schg" and "sappnd" are the administrator's.
        #expect(!script.contains("noschg") && !script.contains("nosappnd"))
    }

    // MARK: The report (V-17)

    /// U+2028, U+0085, vertical tab and form feed used to end a report line early, so the Trash
    /// location was recorded cut short and "Put Back" could take another file.
    @Test func trashLocationsComeBackWithEveryCharacter() throws {
        for name in ["Plug\u{2028}in.vst3", "Plug\u{2029}in.vst3", "Plug\u{85}in.vst3", "Plug\u{0B}in.vst3",
                     "Plug\u{0C}in.vst3", "Plug\rin.vst3", "  spaced  ", "x\n@@UPROOT\tOK\t0\tAA==", "e\u{301}\ttab"] {
            let f = try Fixture()
            let source = try f.file(f.user("Stuff/" + name))
            let trash = try trashFolder(f)
            let results = run([.trash(key: 0, parent: real(f.user("Stuff")), name: name, trashFolder: trash, service: nil)])
            #expect(results[0] == .done(location: trash + "/" + name), "\(name.debugDescription)")
            #expect(!Remover.exists(source) && Remover.exists(trash + "/" + name), "\(name.debugDescription)")
        }
    }

    // MARK: Rights put back (V-18)

    /// Locks and modes lifted for a retry used to stay lifted when the retry failed too and the
    /// password prompt was then cancelled: 500 became 700.
    @Test func liftedRightsArePutBackWhenRemovalFails() async throws {
        let f = try Fixture()
        let parent = f.user("Library/Application Support/Vendor")
        let product = parent + "/Product"
        let stubborn = try f.file(product + "/data.bin")
        // An access rule the user set on their own file: no mode or lock change lets it go.
        _ = Shell.run("/bin/chmod", ["+a", "everyone deny delete", stubborn])
        chmod(product, 0o500)
        chmod(parent, 0o555)
        defer {
            chmod(parent, 0o755)
            chmod(product, 0o755)
            _ = Shell.run("/bin/chmod", ["-N", stubborn])
        }

        let report = await Remover(environment: f.environment, elevator: Declined(), settleDelay: .milliseconds(10))
            .remove([item(product)], mode: .permanent)
        #expect(report.outcomes.first?.succeeded == false)
        #expect(mode(product) == 0o500)
        #expect(mode(parent) == 0o555)
        #expect(Remover.exists(stubborn))
    }

    // MARK: Looking is not the same as finding nothing (V-28)

    /// A folder closed to the user hides what is inside it; that used to count as "already gone".
    @Test func anItemThatCannotBeLookedAtIsNotGone() async throws {
        let f = try Fixture()
        let closed = f.sys("/Library/Closed")
        let inside = try f.file(closed + "/Thing.plist")
        chmod(closed, 0)
        defer { chmod(closed, 0o755) }

        #expect(Presence(path: inside) == .unknown)
        #expect(Remover.exists(inside))
        let report = await Remover(environment: f.environment, elevator: nil, settleDelay: .milliseconds(10))
            .remove([item(inside, kind: .file)], mode: .permanent)
        #expect(report.outcomes.first?.status != .alreadyGone)
        #expect(report.outcomes.first?.succeeded == false)
    }

    // MARK: Processes (V-09, V-32)

    /// Root used to send SIGKILL to whatever process had the number by the time the password was
    /// typed. It now checks that the process still has the start time the scan saw.
    @Test func rootStopsOnlyTheProcessThatWasFound() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["60"]
        try sleeper.run()
        defer { if sleeper.isRunning { sleeper.terminate() } }
        let pid = sleeper.processIdentifier
        let started = try #require(Processes.startTime(of: pid))

        let stale = run([.stopProcess(key: 0, pid: pid, started: PrivilegedScript.startStamp(started - 7_000_000))])
        #expect(stale[0] == .alreadyGone)
        #expect(sleeper.isRunning)

        let live = run([.stopProcess(key: 0, pid: pid, started: PrivilegedScript.startStamp(started))])
        #expect(live[0] == .done(location: nil))
        sleeper.waitUntilExit()
        #expect(sleeper.terminationReason == .uncaughtSignal)
    }

    /// A fixture has no processes; whatever runs belongs to the real machine and stays running.
    @Test func aFixtureStopsNoProcess() async throws {
        let f = try Fixture()
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["60"]
        try sleeper.run()
        defer { if sleeper.isRunning { sleeper.terminate() } }
        let pid = sleeper.processIdentifier
        let path = try #require(Processes.executablePath(of: pid))
        let process = FoundItem(id: "pid:\(pid)", kind: .process, path: path, name: "sleep", category: .processes,
                                relevance: .high, reasons: [], locationTitle: "",
                                detail: .process(pid: pid, ownedByCurrentUser: true, started: Processes.startTime(of: pid)))

        let report = await Remover(environment: f.environment, elevator: UserShell(), settleDelay: .milliseconds(10))
            .remove([process], mode: .permanent)
        #expect(report.outcomes.first?.succeeded == false)
        #expect(sleeper.isRunning)
    }

    // MARK: Fixture files (follows-links)

    /// A fixture's receipts are removed as plain files; a link on the way must not lead out of the fixture.
    @Test func fixtureFilesGoOnlyFromInsideTheFixture() async throws {
        let f = try Fixture()
        let elsewhere = try Fixture()
        let realFile = try elsewhere.file(elsewhere.sys("/receipts/com.example.pkg.plist"))
        try FileManager.default.removeItem(atPath: f.sys("/private/var/db/receipts"))
        try FileManager.default.createSymbolicLink(atPath: f.sys("/private/var/db/receipts"),
                                                   withDestinationPath: elsewhere.sys("/receipts"))
        let receipt = FoundItem(id: "receipt:com.example.pkg", kind: .receipt,
                                path: f.sys("/private/var/db/receipts/com.example.pkg.plist"), name: "com.example.pkg",
                                category: .receipts, relevance: .high, reasons: [], locationTitle: "", needsAdmin: true,
                                detail: .receipt(packageID: "com.example.pkg", version: nil, installed: nil))

        let report = await Remover(environment: f.environment, elevator: nil, settleDelay: .milliseconds(10))
            .remove([receipt], mode: .permanent)
        #expect(report.outcomes.first?.status == .failed(.protectedLocation))
        #expect(Remover.exists(realFile))
        withExtendedLifetime(elsewhere) {}
    }

    // MARK: Handing the script to root (V-21, V-13)

    /// Root runs a script only when it is exactly what the app wrote; the script never appears
    /// on a command line, where `ps` shows it to every local user.
    @Test func rootRunsOnlyTheScriptTheAppWrote() throws {
        let f = try Fixture()
        let script = "echo 'the real script'\nexit 0\n"
        let file = try f.file(f.user("script.sh"), script)
        let hash = try #require(Shell.run("/usr/bin/shasum", ["-a", "256"], input: Data(script.utf8))?.stdout
            .split(separator: " ").first.map(String.init))
        let command = PrivilegedScript.launchCommand(scriptPath: file, sha256: hash)
        #expect(!command.contains("the real script"))

        let genuine = try #require(Shell.run("/bin/sh", ["-c", command]))
        #expect(genuine.status == 0)
        #expect(genuine.stdout == "the real script\n")

        // Another program rewrites the file between the app writing it and root reading it.
        try Data("echo 'something else'\n".utf8).write(to: URL(fileURLWithPath: file))
        let altered = try #require(Shell.run("/bin/sh", ["-c", command]))
        #expect(altered.status == PrivilegedScript.alteredScriptStatus)
        #expect(altered.stdout.isEmpty)

        let missing = try #require(Shell.run("/bin/sh", ["-c", PrivilegedScript.launchCommand(scriptPath: f.user("none"), sha256: hash)]))
        #expect(missing.status == PrivilegedScript.unreadableScriptStatus)
    }

    /// A script far beyond the old 400 000-byte limit runs whole.
    @Test func aLongScriptRunsWhole() async throws {
        let f = try Fixture()
        var steps: [PrivilegedScript.Step] = []
        var paths: [String] = []
        for index in 0..<1100 {
            let name = String(repeating: "long name ", count: 25) + "\(index)"
            paths.append(try f.file(f.user("Many/" + name)))
            steps.append(.delete(key: index, parent: real(f.user("Many")), name: name, service: nil))
        }
        let script = PrivilegedScript(steps: steps, uid: getuid()).render()
        #expect(script.utf8.count > 400_000)
        let results = run(steps)
        #expect(results.count == 1100)
        #expect(results.values.allSatisfy { $0 == .done(location: nil) })
        #expect(paths.allSatisfy { !Remover.exists($0) })
    }

    // MARK: Found in the final review

    /// With a home folder that is a link, a journal could name a protected place by its real path
    /// and pass a check made on the path as written.
    @Test func putBackChecksTheRealHomeToo() throws {
        let f = try Fixture()
        let tester = real(f.home)
        let linked = real(f.sys("/Users")) + "/linked"
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: tester)
        let machine = ScanEnvironment(systemRoot: real(f.root), home: linked)
        let trashed = try f.file(tester + "/.Trash/inbox.mbox", "mail")
        let forged = RemovalOutcome(id: "forged", name: "inbox.mbox", path: tester + "/Library/Mail/inbox.mbox",
                                    kind: .file, status: .trashed(location: trashed), usedAdmin: false, size: 4,
                                    trashStamp: TrashStamp(path: trashed))

        #expect(!TrashRestore.canPutBack(forged, environment: machine))
        #expect(throws: TrashRestore.Refusal.protectedDestination) { try TrashRestore.putBack(forged, environment: machine) }
        #expect(Remover.exists(trashed))
    }

    /// A folder the user closed even to themselves is opened, looked into and then removed, all
    /// without a password, when everything in it turns out to be theirs.
    @Test func aFolderClosedEvenToTheUserIsLookedIntoFirst() async throws {
        let f = try Fixture()
        let product = f.user("Library/Application Support/Vendor/Product")
        try f.file(product + "/Private/secret.bin")
        chmod(product + "/Private", 0)
        defer { chmod(product + "/Private", 0o755) }

        let report = await Remover(environment: f.environment, elevator: Declined(), settleDelay: .milliseconds(10))
            .remove([item(product)], mode: .permanent)
        #expect(report.outcomes.first?.status == .deleted)
        #expect(report.outcomes.first?.usedAdmin == false)
        #expect(!Remover.exists(product))
    }

    /// The script reports a process that outlived SIGKILL with a word of its own, not with an
    /// English sentence that would reach the Russian interface.
    @Test func aProcessThatSurvivesIsReportedAsSuch() {
        #expect(PrivilegedScript.parse("@@UPROOT\tALIVE\t3\t\n")[3] == .stillRunning)
        #expect(!PrivilegedScript(steps: [], uid: 501).render().contains("still running"))
    }

    private func trashFolder(_ f: Fixture) throws -> String {
        try f.directory(f.user(".Trash"))
        return real(f.user(".Trash"))
    }
}
