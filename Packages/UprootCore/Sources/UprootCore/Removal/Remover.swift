import Foundation
import os

/// Removes found items: files go to the Trash or are deleted, processes are stopped,
/// volumes ejected and installer receipts forgotten.
///
/// Everything the current user may do is done directly. What is left over is gathered
/// into one script and run with administrator rights, so there is a single password prompt.
///
/// The work waits on the disk and on system tools, so it never runs on the caller's thread:
/// the app asks from the main actor, and the window must not freeze while a folder is deleted.
public struct Remover: Sendable {
    private let environment: ScanEnvironment
    private let elevator: (any PrivilegeElevator)?
    /// How long to wait before checking that removed items have stayed gone.
    private let settleDelay: Duration
    /// How the remover lets time pass. Tests put events in place of the clock.
    var waiting = Waiting.clock

    /// How many items are looked at, and then moved to the Trash or deleted, at the same time.
    /// Deleting a thousand small files from one folder takes half as long with four threads as
    /// with one; with eight, `realpath` and `unlink` mostly wait for one another in the kernel.
    static let width = 4

    private static let logger = Logger(subsystem: "app.uproot.Uproot", category: "removal")

    public init(environment: ScanEnvironment = .current, elevator: (any PrivilegeElevator)? = nil,
                settleDelay: Duration = .milliseconds(1200)) {
        self.environment = environment
        self.elevator = elevator
        self.settleDelay = settleDelay
    }

    /// Working on a fixture tree: nothing outside it may be changed, so system tools stay out of it.
    private var isFixture: Bool { !environment.systemRoot.isEmpty }

    /// Removes `items` and says what became of each, in the order of the list within each kind.
    ///
    /// `@concurrent`: called from the main actor, this still runs off it, whatever the module's
    /// default for where async functions run. What blocks runs on threads of its own.
    @concurrent
    public func remove(_ items: [FoundItem], mode: RemovalMode,
                       progress: (@Sendable (RemovalProgress) -> Void)? = nil) async -> RemovalReport {
        let start = ContinuousClock.now
        // Stop what is running first, so nothing rewrites its files while they are being removed.
        // Within a kind the list keeps its own order, and so does the report.
        let ordered = items.enumerated()
            .sorted { (Self.order($0.element.kind), $0.offset) < (Self.order($1.element.kind), $1.offset) }
            .map(\.element)
        Self.logger.info("Removal started: \(ordered.count) items, mode \(mode.rawValue, privacy: .public)")
        let counter = ProgressCounter(total: ordered.count, report: progress)

        // Everything on disk is pinned down and looked through before anything changes. The user's
        // own launch agents are unloaded before the processes are stopped: stopped while still
        // loaded, a job that keeps its program alive would only start it again. An agent whose
        // plist then stays is loaded again below, so nothing is left half removed.
        let (preparations, unloadedAgents) = await Self.onOwnThread {
            let preparations = self.prepareAll(ordered)
            return (preparations, self.unloadAgents(ordered, preparations: preparations))
        }

        var ledger = Ledger()
        for item in ordered where item.kind == .process {
            counter.starting(item.name)
            await stop(item, into: &ledger)
            counter.finished()
        }
        ledger = await Self.onOwnThread { [ledger] in
            var ledger = ledger
            self.removeFromDisk(ordered, preparations: preparations, mode: mode, counter: counter, into: &ledger)
            return ledger
        }

        if !ledger.keyed.isEmpty {
            if ledger.removedAudioUnit && !isFixture { ledger.steps.append(.refreshAudioUnits) }
            progress?(RemovalProgress(phase: .waitingForAdministrator, completed: ordered.count - ledger.keyed.count,
                                      total: ordered.count, currentName: ""))
            let results = await runPrivileged(ledger.serviceSteps + ledger.steps)
            ledger.record(results, mode: mode)
        }
        if !isFixture, ledger.removedAudioUnit || !unloadedAgents.isEmpty {
            await Self.onOwnThread { [ledger] in self.restoreServices(after: ledger, unloadedAgents: unloadedAgents) }
        }

        // A program still loaded elsewhere, such as a plug-in inside a running host, may write
        // its files straight back. Catch that here instead of leaving the user to find out later.
        progress?(RemovalProgress(phase: .verifying, completed: ordered.count, total: ordered.count, currentName: ""))
        let removedFromDisk = ledger.outcomes.values.filter {
            switch $0.status {
            case .trashed, .deleted: true
            default: false
            }
        }
        if !removedFromDisk.isEmpty {
            await waiting.settle(settleDelay)
            let returned = await Self.onOwnThread { Self.stillPresent(removedFromDisk) }
            for id in returned {
                ledger.outcomes[id]?.status = .reappeared
            }
        }

        let report = RemovalReport(mode: mode, date: Date(), outcomes: ordered.compactMap { ledger.outcomes[$0.id] })
        Self.log(report, since: start)
        return report
    }

    // MARK: Bookkeeping

    /// What a removal has come to so far. Each step of `remove` takes it over from the one before,
    /// so no two threads ever hold it at the same time.
    private struct Ledger: Sendable {
        var outcomes: [String: RemovalOutcome] = [:]
        /// Daemon plists: these go before the processes are stopped, and unloading a daemon stops its own.
        var serviceSteps: [PrivilegedScript.Step] = []
        var steps: [PrivilegedScript.Step] = []
        var keyed: [Int: FoundItem] = [:]
        var removedAudioUnit = false

        mutating func record(_ item: FoundItem, _ status: RemovalOutcome.Status, admin: Bool = false,
                             stamp: TrashStamp? = nil) {
            outcomes[item.id] = RemovalOutcome(id: item.id, name: item.name, path: item.path, kind: item.kind,
                                               status: status, usedAdmin: admin, size: item.size, trashStamp: stamp)
        }

        mutating func postpone(_ item: FoundItem, beforeProcesses: Bool = false, _ make: (Int) -> PrivilegedScript.Step) {
            let key = keyed.count
            keyed[key] = item
            if beforeProcesses { serviceSteps.append(make(key)) } else { steps.append(make(key)) }
        }

        /// What the administrator's script did with each item handed over to it.
        mutating func record(_ results: PrivilegedResult, mode: RemovalMode) {
            for (key, item) in keyed {
                switch results {
                case .cancelled:
                    record(item, .cancelled)
                case .unavailable:
                    record(item, .failed(.adminUnavailable), admin: true)
                case .failed(let message):
                    record(item, .failed(.message(message)), admin: true)
                case .completed(let byKey):
                    let status = Remover.status(for: item, result: byKey[key], mode: mode)
                    var stamp: TrashStamp?
                    if case .trashed(let location?) = status { stamp = TrashStamp(path: location) }
                    record(item, status, admin: true, stamp: stamp)
                }
            }
        }
    }

    /// Counts the items done and passes progress on, from whichever thread is removing. The count
    /// only goes up: two threads reporting at once must not show 6 items done and then 5.
    private final class ProgressCounter: Sendable {
        private let done = OSAllocatedUnfairLock(initialState: 0)
        private let total: Int
        private let report: (@Sendable (RemovalProgress) -> Void)?

        init(total: Int, report: (@Sendable (RemovalProgress) -> Void)?) {
            self.total = total
            self.report = report
        }

        /// Work on the item called `name` begins now.
        func starting(_ name: String) {
            guard let report else { return }
            let total = total
            done.withLock { report(RemovalProgress(phase: .removing, completed: $0, total: total, currentName: name)) }
        }

        func finished() {
            done.withLock { $0 += 1 }
        }
    }

    // MARK: Threads and waiting

    /// The remover's waits for time to pass. Tests replace them with events, so that a busy
    /// machine makes a test slower instead of failing it.
    struct Waiting: Sendable {
        /// Waits until `isOver` holds or `limit` has passed, and says whether it holds. A process
        /// that was sent a signal is given its time this way.
        var until: @Sendable (_ limit: Duration, _ isOver: @Sendable () -> Bool) async -> Bool
        /// Waits before what was removed is looked for again.
        var settle: @Sendable (_ delay: Duration) async -> Void

        static let clock = Waiting(until: { limit, isOver in
            let deadline = ContinuousClock.now + limit
            while !isOver() {
                guard ContinuousClock.now < deadline else { return false }
                // Detached, the pause is not cut short when the removal is cancelled: a process
                // asked to quit still gets its full time before it is killed.
                await Task.detached { try? await Task.sleep(for: .milliseconds(20)) }.value
            }
            return true
        }, settle: { delay in
            try? await Task.sleep(for: delay)
        })
    }

    /// Runs blocking work on a thread of its own and waits for it without holding a thread: while
    /// the disk or a tool takes its time, neither the main thread nor the shared pool of tasks waits.
    private static func onOwnThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            let thread = Thread { continuation.resume(returning: work()) }
            // The person who asked is watching the progress: this is their work, not upkeep in the background.
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    /// Blocking work must never run on the main thread, where it would freeze the window. A debug
    /// build stops at the first slip instead of hanging now and then.
    private static func requireBackgroundThread() {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
    }

    /// Runs `first` on this thread and `second` on another at the same time, and gives back both results.
    private static func together<A: Sendable, B: Sendable>(_ first: () -> A, _ second: @escaping @Sendable () -> B) -> (A, B) {
        let other = OSAllocatedUnfairLock<B?>(initialState: nil)
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            let result = second()
            other.withLock { $0 = result }
        }
        let result = first()
        group.wait()
        // The other thread always leaves its result; were it ever missing, it is made here instead.
        return (result, other.withLock { $0 } ?? second())
    }

    /// Runs `work` for every index in `groups`, up to `width` groups at a time and the indices of
    /// one group one after another, in the group's order. Results come back by index.
    private static func inParallel<T: Sendable>(_ groups: [[Int]], count: Int, _ work: @Sendable (Int) -> T) -> [T?] {
        let results = OSAllocatedUnfairLock(initialState: [T?](repeating: nil, count: count))
        let next = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: min(width, groups.count)) { _ in
            while true {
                let group = next.withLock { taken -> Int in
                    defer { taken += 1 }
                    return taken
                }
                guard group < groups.count else { return }
                for index in groups[group] {
                    let result = work(index)
                    results.withLock { $0[index] = result }
                }
            }
        }
        return results.withLock { $0 }
    }

    // MARK: Preparation

    private enum Preparation: Sendable {
        case ready(RemovalTarget, TreeSurvey, ConflictKeys)
        /// Decided before anything was touched.
        case settled(RemovalOutcome.Status)
    }

    /// Looks at every item on disk, several at a time: looking changes nothing.
    private func prepareAll(_ ordered: [FoundItem]) -> [String: Preparation] {
        Self.requireBackgroundThread()
        let onDisk = ordered.filter(\.isOnDisk)
        // Each of the two judges takes a couple of milliseconds to set up, so they are set up together.
        let (placement, realPlacement) = Self.together({ PlacementResolver(environment: environment) },
                                                       { PlacementResolver(environment: environment.resolvingLinks) })
        let folders = FolderLookup()
        let looks = Self.inParallel(onDisk.indices.map { [$0] }, count: onDisk.count) { index in
            self.prepare(onDisk[index], placement: placement, realPlacement: realPlacement, folders: folders)
        }
        var preparations: [String: Preparation] = [:]
        for (item, look) in zip(onDisk, looks) {
            // An item that was somehow not looked at is refused: nothing unseen is removed.
            preparations[item.id] = look ?? .settled(.failed(.protectedLocation))
        }
        return preparations
    }

    /// Whatever the list says, the folders macOS is built on stay where they are, however their
    /// path is written or reached, and so does everything outside the machine this remover was
    /// given and everything the system itself has marked as not to be removed, at any depth.
    private func prepare(_ item: FoundItem, placement: PlacementResolver, realPlacement: PlacementResolver,
                         folders: FolderLookup) -> Preparation {
        switch RemovalTarget.resolve(item.path, placement: placement, realPlacement: realPlacement, folders: folders) {
        case .refused:
            Self.logger.notice("Refused a protected place: \(item.path, privacy: .private)")
            return .settled(.failed(.protectedLocation))
        case .absent:
            return .settled(.alreadyGone)
        case .unreadable(let code):
            return .settled(.failed(.message(Self.errorText(code))))
        case .found(let target):
            if Presence(path: target.path) == .absent { return .settled(.alreadyGone) }
            let survey = TreeSurvey.of(target.path, uid: environment.uid)
            if survey.hasSystemLock {
                Self.logger.notice("Refused an item with a system lock inside: \(target.path, privacy: .private)")
                return .settled(.failed(.protectedLocation))
            }
            return .ready(target, survey, ConflictKeys(target))
        }
    }

    /// The system's text for an error number. Several items are looked at at once, and `strerror`
    /// may write every answer into one buffer.
    private static func errorText(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        _ = strerror_r(code, &buffer, buffer.count)
        return String(nullTerminated: buffer)
    }

    private func unloadAgents(_ ordered: [FoundItem], preparations: [String: Preparation]) -> [(id: String, plist: String)] {
        guard !isFixture else { return [] }
        var unloaded: [(id: String, plist: String)] = []
        for item in ordered {
            guard case .launchJob(let label, false) = item.detail, case .ready(let target, _, _)? = preparations[item.id],
                  Shell.run("/bin/launchctl", ["bootout", "gui/\(environment.uid)/\(label)"])?.succeeded == true
            else { continue }
            unloaded.append((item.id, target.path))
        }
        return unloaded
    }

    // MARK: Direct removal

    private enum DirectResult: Sendable {
        case done(RemovalOutcome.Status, TrashStamp?)
        case needsAdmin
        case failed(RemovalFailure)
    }

    /// Volumes, then files, folders, bundles and links, then receipts.
    private func removeFromDisk(_ ordered: [FoundItem], preparations: [String: Preparation], mode: RemovalMode,
                                counter: ProgressCounter, into ledger: inout Ledger) {
        Self.requireBackgroundThread()
        for item in ordered where item.kind == .volume {
            counter.starting(item.name)
            ledger.record(item, isFixture ? discardFixtureFiles([item.path], as: .ejected) : Self.eject(item.path))
            counter.finished()
        }

        removeFiles(ordered.filter(\.isOnDisk), preparations: preparations, mode: mode, counter: counter, into: &ledger)

        for item in ordered where item.kind == .receipt {
            counter.starting(item.name)
            defer { counter.finished() }
            guard case .receipt(let packageID, _, _) = item.detail else { continue }
            if isFixture {
                // A fixture's receipts are plain files; the real package database is never touched.
                let bom = (item.path as NSString).deletingPathExtension + ".bom"
                ledger.record(item, discardFixtureFiles([item.path, bom], as: .forgotten))
            } else {
                ledger.postpone(item) { .forgetReceipt(key: $0, packageID: packageID) }
            }
        }
    }

    /// Files, folders, bundles and links. The first, plain try at each runs several at a time.
    /// What that leaves is tried again one item at a time, with the user's own locks and modes
    /// lifted, and what still stays goes to the administrator's script.
    private func removeFiles(_ files: [FoundItem], preparations: [String: Preparation], mode: RemovalMode,
                             counter: ProgressCounter, into ledger: inout Ledger) {
        var plain: [(item: FoundItem, target: RemovalTarget, survey: TreeSurvey, keys: ConflictKeys)] = []
        for item in files {
            guard case .ready(let target, let survey, let keys) = preparations[item.id] else {
                counter.starting(item.name)
                if case .settled(let status) = preparations[item.id] { ledger.record(item, status) }
                counter.finished()
                continue
            }
            // A daemon's plist always goes through root, so that the daemon is unloaded in the
            // same step and only once its plist is really gone.
            if case .launchJob(let label, true) = item.detail, !isFixture {
                counter.starting(item.name)
                hand(item, target, mode: mode, service: label, into: &ledger)
                counter.finished()
                continue
            }
            plain.append((item, target, survey, keys))
        }

        let firstTries = Self.firstTries(plain.map(\.target), keys: plain.map(\.keys), names: plain.map(\.item.name),
                                         mode: mode, counter: counter)
        for (entry, firstTry) in zip(plain, firstTries) {
            var result = firstTry
            if case .needsAdmin = firstTry {
                // One item at a time: two items in one folder would each open that folder and
                // close it again while the other was still at work in it.
                counter.starting(entry.item.name)
                // An item that went with a folder removed just before it needs nobody's password.
                result = Self.exists(entry.target.path)
                    ? Self.removeWithOwnRights(entry.target, survey: entry.survey, mode: mode, uid: environment.uid)
                    : .done(.alreadyGone, nil)
            }
            switch result {
            case .done(let status, let stamp):
                ledger.record(entry.item, status, stamp: stamp)
                if entry.target.name.hasSuffix(".component") { ledger.removedAudioUnit = true }
            case .failed(let failure):
                ledger.record(entry.item, .failed(failure))
            case .needsAdmin:
                hand(entry.item, entry.target, mode: mode, service: nil, into: &ledger)
            }
            if case .needsAdmin = firstTry { counter.finished() }
        }
    }

    /// Hands a file over to the administrator's script.
    private func hand(_ item: FoundItem, _ target: RemovalTarget, mode: RemovalMode, service: String?,
                      into ledger: inout Ledger) {
        if target.name.hasSuffix(".component") { ledger.removedAudioUnit = true }
        switch mode {
        case .permanent:
            ledger.postpone(item, beforeProcesses: service != nil) {
                .delete(key: $0, parent: target.parent, name: target.name, service: service)
            }
        case .trash:
            switch trashFolder(for: target) {
            case .success(let trash):
                ledger.postpone(item, beforeProcesses: service != nil) {
                    .trash(key: $0, parent: target.parent, name: target.name, trashFolder: trash, service: service)
                }
            case .failure(let problem):
                ledger.record(item, .failed(.message(problem.text)))
            }
        }
    }

    /// The first try at each target, with the user's rights as they are and nothing lifted, up to
    /// `width` at a time. The first try never changes a mode or a lock, so items in one folder may
    /// go together; items that could meet in the Trash or lie one inside another go one by one.
    private static func firstTries(_ targets: [RemovalTarget], keys: [ConflictKeys], names: [String], mode: RemovalMode,
                                   counter: ProgressCounter) -> [DirectResult] {
        let results = inParallel(conflictGroups(keys), count: targets.count) { index in
            counter.starting(names[index])
            let result = attemptRemoval(targets[index].path, mode: mode)
            // What needs a second try is counted once that try is over.
            if case .needsAdmin = result {} else { counter.finished() }
            return result
        }
        // An item that was somehow not tried yet gets the full second try.
        return results.map { $0 ?? .needsAdmin }
    }

    /// What tells whether two items may be removed at the same time; see `conflictGroups`.
    struct ConflictKeys: Sendable, Equatable {
        /// The target's path the way APFS compares paths: case and Unicode normalization ignored.
        var path: String
        /// The target's name the way the Trash would compare it; see `trashNameKey`.
        var name: String

        init(_ target: RemovalTarget) {
            path = PathText.key(target.path)
            name = Remover.trashNameKey(target.name)
        }
    }

    /// The items that must not be removed at the same time, as groups of indices. Each group keeps
    /// the order of the list and goes one item after another; the longest group comes first.
    ///
    /// The Trash keeps names apart by adding to them: "Plugin.vst3" may arrive there as
    /// "Plugin 2.vst3". Two items moved at once could each pick the same free name, and one could
    /// end up over the other. An item inside another one would disappear under the hands of the
    /// one removing it. Both kinds of pair go one after the other, as every item used to.
    static func conflictGroups(_ keys: [ConflictKeys]) -> [[Int]] {
        var leader = Array(keys.indices)
        func find(_ index: Int) -> Int {
            var index = index
            while leader[index] != index {
                leader[index] = leader[leader[index]]
                index = leader[index]
            }
            return index
        }
        func join(_ first: Int, _ second: Int) {
            let (a, b) = (find(first), find(second))
            if a != b { leader[max(a, b)] = min(a, b) }
        }

        var byName: [String: Int] = [:]
        var byPath: [String: Int] = [:]
        for (index, key) in keys.enumerated() {
            if let other = byName[key.name] { join(other, index) } else { byName[key.name] = index }
            if let other = byPath[key.path] { join(other, index) } else { byPath[key.path] = index }
        }
        // A folder shorter than every listed path cannot be one of them, so the walk up stops there.
        let shortest = keys.map(\.path.utf8.count).min() ?? 0
        for (index, key) in keys.enumerated() {
            var ancestor = Substring(key.path)
            while let slash = ancestor.lastIndex(of: "/"), slash > ancestor.startIndex {
                ancestor = ancestor[..<slash]
                guard ancestor.utf8.count >= shortest else { break }
                if let other = byPath[String(ancestor)] { join(other, index) }
            }
        }

        var groups: [Int: [Int]] = [:]
        var leaders: [Int] = []
        for index in keys.indices {
            let group = find(index)
            if groups[group] == nil { leaders.append(group) }
            groups[group, default: []].append(index)
        }
        // The longest group first, so that it does not start last and finish long after the rest.
        return leaders.map { groups[$0] ?? [] }.enumerated()
            .sorted { ($1.element.count, $0.offset) < ($0.element.count, $1.offset) }
            .map(\.element)
    }

    /// The name an item has in the Trash, give or take the number or the time the Trash adds to keep
    /// names apart: "Plugin.vst3", "plugin.vst3", "Plugin 2.vst3" and "Plugin 10.31.20.vst3" are all
    /// "plugin.vst3". "Pro-Q 3" and "Pro-Q 4" are one name to it as well: that costs only speed.
    static func trashNameKey(_ name: String) -> String {
        let folded = PathText.key(name)
        // "Plugin 10.31.20" has no extension: the last dot belongs to the time.
        var suffix = (folded as NSString).pathExtension
        if !suffix.contains(where: \.isLetter) { suffix = "" }
        var words = (suffix.isEmpty ? folded : String(folded.dropLast(suffix.count + 1))).split(separator: " ")
        // A number, a time written with dots, dashes or colons, and the "AM"/"PM" after it.
        while words.count > 1, let last = words.last,
              last == "am" || last == "pm" || last.allSatisfy({ $0.isNumber || ".-:".contains($0) }) {
            words.removeLast()
        }
        let stem = words.joined(separator: " ")
        return suffix.isEmpty ? stem : stem + "." + suffix
    }

    /// The second try at an item the user could not remove as things were.
    private static func removeWithOwnRights(_ target: RemovalTarget, survey: TreeSurvey, mode: RemovalMode,
                                            uid: uid_t) -> DirectResult {
        // The user's own locks and read-only modes may be lifted without a password, but only when
        // everything in the item is theirs: otherwise the removal would still fail on what is not,
        // and the tree would be left opened up for nothing. Their own folder around it may be
        // opened too, so that no root ever works in a folder the user controls.
        guard survey.ownedByUser, survey.complete, let parent = ParentAccess.open(target.parent, uid: uid) else {
            return .needsAdmin
        }
        defer { parent.close() }
        let unlocking = Unlocking.open(target.path, wholeTree: mode == .permanent)
        // A folder the user had closed even to themselves is open now, and what it holds was not
        // seen before: a file of root's or a system lock in there would leave the deletion half done.
        if mode == .permanent, survey.hasClosedFolders {
            let inside = TreeSurvey.of(target.path, uid: uid)
            if inside.hasSystemLock || !inside.ownedByUser || !inside.complete || inside.hasClosedFolders {
                unlocking.restore()
                guard inside.hasSystemLock else { return .needsAdmin }
                logger.notice("Refused an item with a system lock in a closed folder: \(target.path, privacy: .private)")
                return .failed(.protectedLocation)
            }
        }
        let retry = attemptRemoval(target.path, mode: mode)
        if case .done = retry {} else { unlocking.restore() }
        return retry
    }

    private static func attemptRemoval(_ path: String, mode: RemovalMode) -> DirectResult {
        let url = URL(fileURLWithPath: path)
        do {
            switch mode {
            case .trash:
                var location: NSURL?
                try FileManager.default.trashItem(at: url, resultingItemURL: &location)
                let trashed = location?.path
                return .done(.trashed(location: trashed), trashed.flatMap { TrashStamp(path: $0) })
            case .permanent:
                try FileManager.default.removeItem(at: url)
                return .done(.deleted, nil)
            }
        } catch {
            if Presence(path: path) == .absent { return .done(mode == .trash ? .trashed(location: nil) : .deleted, nil) }
            if isPermissionError(error as NSError) { return .needsAdmin }
            return .failed(.message(error.localizedDescription))
        }
    }

    private static func isPermissionError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
           [NSFileWriteNoPermissionError, NSFileReadNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(error.code) {
            return true
        }
        if error.domain == NSPOSIXErrorDomain, [Int(EPERM), Int(EACCES)].contains(error.code) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return isPermissionError(underlying) }
        return false
    }

    /// False only when nothing is at `path`. A path that cannot be checked, because a folder on the
    /// way is closed to the user, counts as still there: "could not look" is not "gone".
    static func exists(_ path: String) -> Bool {
        Presence(path: path) != .absent
    }

    /// The ids of removed items that are back on disk, looked for several at a time.
    private static func stillPresent(_ removed: [RemovalOutcome]) -> [String] {
        requireBackgroundThread()
        let present = inParallel(removed.indices.map { [$0] }, count: removed.count) {
            Presence(path: removed[$0].path) == .present
        }
        return zip(removed, present).filter { $0.1 == true }.map(\.0.id)
    }

    private struct TrashProblem: Error {
        var text: String
    }

    /// The Trash of the volume the item is on, made by the user if it is not there yet: a Trash
    /// that root made would be root's, and root never works in a place the user may swap.
    private func trashFolder(for target: RemovalTarget) -> Result<String, TrashProblem> {
        let folder: String
        if isFixture {
            // A fixture's things never go to the real Trash.
            folder = environment.home + "/.Trash"
            do {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            } catch {
                return .failure(TrashProblem(text: error.localizedDescription))
            }
        } else {
            do {
                folder = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                     appropriateFor: URL(fileURLWithPath: target.path), create: true).path
            } catch {
                return .failure(TrashProblem(text: error.localizedDescription))
            }
        }
        guard let resolved = realpath(folder, nil) else {
            return .failure(TrashProblem(text: String(cString: strerror(errno))))
        }
        defer { free(resolved) }
        return .success(String(cString: resolved))
    }

    // MARK: Processes and volumes

    private enum TerminationResult { case stopped, gone, notPermitted, survived }

    private func stop(_ item: FoundItem, into ledger: inout Ledger) async {
        guard case .process(let pid, _, let started) = item.detail else { return }
        // A fixture has no processes of its own: whatever runs belongs to the real machine.
        guard !isFixture else {
            Self.logger.notice("Refused to stop process \(pid) while working on a fixture")
            ledger.record(item, .failed(.protectedLocation))
            return
        }
        switch await terminate(pid, path: item.path, started: started) {
        case .stopped: ledger.record(item, .terminated)
        case .gone: ledger.record(item, .alreadyGone)
        case .survived: ledger.record(item, .failed(.stillRunning))
        case .notPermitted:
            guard let started else {
                ledger.record(item, .failed(.accessDenied))
                return
            }
            ledger.postpone(item) { .stopProcess(key: $0, pid: pid, started: PrivilegedScript.startStamp(started)) }
        }
    }

    /// Signals `pid` only while it is still the process the scan saw, the same program started at
    /// the same moment, and checks that again before every signal: process numbers are reused.
    private func terminate(_ pid: pid_t, path: String, started: UInt64?) async -> TerminationResult {
        @Sendable func isTheOneFound() -> Bool {
            Processes.executablePath(of: pid) == path && (started == nil || Processes.startTime(of: pid) == started)
        }
        guard isTheOneFound() else { return .gone }
        if kill(pid, SIGTERM) != 0 {
            return errno == EPERM ? .notPermitted : .gone
        }
        // Three seconds to save its work and quit; a process that has quit has no path any more.
        if await waiting.until(.seconds(3), { !isTheOneFound() }) { return .stopped }
        if isTheOneFound() { kill(pid, SIGKILL) }
        return await waiting.until(.milliseconds(500), { !isTheOneFound() }) ? .stopped : .survived
    }

    /// A fixture's receipts and volumes are plain files. They go only while they really are inside
    /// the fixture: a link on the way must not take a file of the real machine along.
    private func discardFixtureFiles(_ paths: [String], as status: RemovalOutcome.Status) -> RemovalOutcome.Status {
        let root = environment.resolvingLinks.systemRoot
        let rootKey = PathText.normalizedKey(root) ?? PathText.key(root)
        for path in paths {
            guard let clean = PathText.normalized(path) else {
                Self.logger.notice("Refused a fixture file that cannot be judged: \(path, privacy: .private)")
                return .failed(.protectedLocation)
            }
            guard let resolved = realpath((clean as NSString).deletingLastPathComponent, nil) else {
                if errno == ENOENT || errno == ENOTDIR { continue }
                return .failed(.message(String(cString: strerror(errno))))
            }
            let parent = String(cString: resolved)
            free(resolved)
            guard PathText.key(parent + "/").hasPrefix(rootKey + "/") else {
                Self.logger.notice("Refused a fixture file that leads out of the fixture: \(path, privacy: .private)")
                return .failed(.protectedLocation)
            }
            let target = parent + "/" + (clean as NSString).lastPathComponent
            guard Presence(path: target) != .absent else { continue }
            do {
                try FileManager.default.removeItem(atPath: target)
            } catch {
                return .failed(.message(error.localizedDescription))
            }
        }
        return status
    }

    private static func eject(_ mountPoint: String) -> RemovalOutcome.Status {
        guard Presence(path: mountPoint) != .absent, isMountPoint(mountPoint) else { return .alreadyGone }
        guard let output = Shell.run("/usr/sbin/diskutil", ["eject", mountPoint]) else {
            return .failed(.message("diskutil"))
        }
        // The disk decides, not the exit status: the volume is gone when nothing is mounted there.
        if !isMountPoint(mountPoint) { return .ejected }
        let text = (output.stderr.isEmpty ? output.stdout : output.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(.message(text))
    }

    /// True while a volume is mounted at `path` itself.
    static func isMountPoint(_ path: String) -> Bool {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return false }
        let mountedOn = withUnsafePointer(to: &info.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return mountedOn == path
    }

    /// After the files: the Audio Unit registrar starts again if a plug-in went, and an agent
    /// whose plist stayed is loaded again.
    private func restoreServices(after ledger: Ledger, unloadedAgents: [(id: String, plist: String)]) {
        Self.requireBackgroundThread()
        if ledger.removedAudioUnit {
            // The user's own registrar; launchd starts a fresh one that rescans the plug-in folders.
            Shell.run("/usr/bin/killall", ["-9", "AudioComponentRegistrar"])
        }
        for agent in unloadedAgents where !(ledger.outcomes[agent.id]?.succeeded ?? false) {
            if Presence(path: agent.plist) == .present {
                Shell.run("/bin/launchctl", ["bootstrap", "gui/\(environment.uid)", agent.plist])
            }
        }
    }

    // MARK: Privileged work

    private enum PrivilegedResult: Sendable {
        case completed([Int: PrivilegedScript.StepResult])
        case cancelled
        case unavailable
        case failed(String)
    }

    private func runPrivileged(_ steps: [PrivilegedScript.Step]) async -> PrivilegedResult {
        guard let elevator else {
            Self.logger.notice("\(steps.count) steps need administrator rights, and there is no way to ask for them")
            return .unavailable
        }
        Self.logger.info("Asking for administrator rights for \(steps.count) steps")
        let script = PrivilegedScript(steps: steps, uid: environment.uid).render()
        do {
            let results = PrivilegedScript.parse(try await elevator.runAsRoot(script: script))
            Self.logger.info("The administrator's script reported on \(results.count) of \(steps.count) steps")
            return .completed(results)
        } catch ElevationError.cancelled {
            Self.logger.notice("The password prompt was dismissed")
            return .cancelled
        } catch ElevationError.failed(let message) {
            Self.logger.error("The administrator's script did not run: \(message, privacy: .private)")
            return .failed(message)
        } catch {
            Self.logger.error("The administrator's script did not run: \(error.localizedDescription, privacy: .private)")
            return .failed(error.localizedDescription)
        }
    }

    private static func status(for item: FoundItem, result: PrivilegedScript.StepResult?, mode: RemovalMode) -> RemovalOutcome.Status {
        switch result {
        case .done(let location):
            switch item.kind {
            case .receipt: return .forgotten
            case .process: return .terminated
            case .volume: return .ejected
            case .file, .folder, .bundle, .symlink:
                return mode == .trash ? .trashed(location: location) : .deleted
            }
        case .alreadyGone:
            return .alreadyGone
        case .locationChanged:
            return .failed(.locationChanged)
        case .systemLocked:
            return .failed(.protectedLocation)
        case .stillRunning:
            return .failed(.stillRunning)
        case .failed(let message):
            let denied = message.localizedCaseInsensitiveContains("Operation not permitted")
            return .failed(denied ? .accessDenied : .message(message))
        case nil:
            return .failed(.message(""))
        }
    }

    private static func order(_ kind: ItemKind) -> Int {
        switch kind {
        case .process: 0
        case .volume: 1
        case .file, .folder, .bundle, .symlink: 2
        case .receipt: 3
        }
    }

    // MARK: Journal

    /// One line for every item that did not go, and one for the whole removal.
    private static func log(_ report: RemovalReport, since start: ContinuousClock.Instant) {
        for outcome in report.problems {
            switch outcome.status {
            case .failed(let failure):
                var detail = ""
                if case .message(let text) = failure { detail = text }
                logger.error("""
                    Not removed, \(failureName(failure), privacy: .public): \(outcome.path, privacy: .private) \
                    \(detail, privacy: .private)
                    """)
            case .cancelled:
                logger.notice("Not removed, the password prompt was dismissed: \(outcome.path, privacy: .private)")
            case .reappeared:
                logger.error("Came back after removal: \(outcome.path, privacy: .private)")
            case .trashed, .deleted, .terminated, .ejected, .forgotten, .alreadyGone:
                break
            }
        }
        let (seconds, attoseconds) = (ContinuousClock.now - start).components
        let milliseconds = Double(seconds) * 1000 + Double(attoseconds) / 1e15
        logger.info("""
            Removal finished: \(report.outcomes.count) items, \(report.succeeded.count) removed, \
            \(report.problems.count) problems, \(report.outcomes.filter(\.usedAdmin).count) through the administrator, \
            \(milliseconds, format: .fixed(precision: 1)) ms
            """)
    }

    private static func failureName(_ failure: RemovalFailure) -> String {
        switch failure {
        case .accessDenied: "accessDenied"
        case .adminUnavailable: "adminUnavailable"
        case .protectedLocation: "protectedLocation"
        case .locationChanged: "locationChanged"
        case .stillRunning: "stillRunning"
        case .message: "message"
        }
    }
}
