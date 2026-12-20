import Foundation

/// Removes found items: files go to the Trash or are deleted, processes are stopped,
/// volumes ejected and installer receipts forgotten.
///
/// Everything the current user may do is done directly. What is left over is gathered
/// into one script and run with administrator rights, so there is a single password prompt.
public struct Remover: Sendable {
    private let environment: ScanEnvironment
    private let elevator: (any PrivilegeElevator)?
    /// How long to wait before checking that removed items have stayed gone.
    private let settleDelay: Duration

    public init(environment: ScanEnvironment = .current, elevator: (any PrivilegeElevator)? = nil,
                settleDelay: Duration = .milliseconds(1200)) {
        self.environment = environment
        self.elevator = elevator
        self.settleDelay = settleDelay
    }

    /// Working on a fixture tree: nothing outside it may be changed, so system tools stay out of it.
    private var isFixture: Bool { !environment.systemRoot.isEmpty }

    public func remove(_ items: [FoundItem], mode: RemovalMode,
                       progress: (@Sendable (RemovalProgress) -> Void)? = nil) async -> RemovalReport {
        // Stop what is running first, so nothing rewrites its files while they are being removed.
        let ordered = items.sorted { Self.order($0.kind) < Self.order($1.kind) }
        var outcomes: [String: RemovalOutcome] = [:]
        /// Daemon plists: these go before the processes are stopped, and unloading a daemon stops its own.
        var serviceSteps: [PrivilegedScript.Step] = []
        var steps: [PrivilegedScript.Step] = []
        var keyed: [Int: FoundItem] = [:]
        var removedAudioUnit = false
        let placement = PlacementResolver(environment: environment)
        let realPlacement = PlacementResolver(environment: environment.resolvingLinks)

        func record(_ item: FoundItem, _ status: RemovalOutcome.Status, admin: Bool = false, stamp: TrashStamp? = nil) {
            outcomes[item.id] = RemovalOutcome(id: item.id, name: item.name, path: item.path, kind: item.kind,
                                               status: status, usedAdmin: admin, size: item.size, trashStamp: stamp)
        }
        func postpone(_ item: FoundItem, beforeProcesses: Bool = false, _ make: (Int) -> PrivilegedScript.Step) {
            let key = keyed.count
            keyed[key] = item
            if beforeProcesses { serviceSteps.append(make(key)) } else { steps.append(make(key)) }
        }

        // Everything on disk is pinned down and looked through before anything changes.
        var preparations: [String: Preparation] = [:]
        for item in ordered where item.isOnDisk {
            preparations[item.id] = prepare(item, placement: placement, realPlacement: realPlacement)
        }
        // The user's own launch agents are unloaded before the processes are stopped: stopped while
        // still loaded, a job that keeps its program alive would only start it again. An agent whose
        // plist then stays is loaded again below, so nothing is left half removed.
        var unloadedAgents: [(id: String, plist: String)] = []
        if !isFixture {
            for item in ordered {
                guard case .launchJob(let label, false) = item.detail, case .ready(let target, _)? = preparations[item.id],
                      Shell.run("/bin/launchctl", ["bootout", "gui/\(environment.uid)/\(label)"])?.succeeded == true
                else { continue }
                unloadedAgents.append((item.id, target.path))
            }
        }

        for (index, item) in ordered.enumerated() {
            progress?(RemovalProgress(phase: .removing, completed: index, total: ordered.count, currentName: item.name))
            switch item.kind {
            case .process:
                guard case .process(let pid, _, let started) = item.detail else { continue }
                // A fixture has no processes of its own: whatever runs belongs to the real machine.
                guard !isFixture else {
                    record(item, .failed(.protectedLocation))
                    continue
                }
                switch Self.terminate(pid, path: item.path, started: started) {
                case .stopped: record(item, .terminated)
                case .gone: record(item, .alreadyGone)
                case .survived: record(item, .failed(.stillRunning))
                case .notPermitted:
                    guard let started else {
                        record(item, .failed(.accessDenied))
                        continue
                    }
                    postpone(item) { .stopProcess(key: $0, pid: pid, started: PrivilegedScript.startStamp(started)) }
                }

            case .volume:
                record(item, isFixture ? discardFixtureFiles([item.path], as: .ejected) : Self.eject(item.path))

            case .receipt:
                guard case .receipt(let packageID, _, _) = item.detail else { continue }
                if isFixture {
                    // A fixture's receipts are plain files; the real package database is never touched.
                    let bom = (item.path as NSString).deletingPathExtension + ".bom"
                    record(item, discardFixtureFiles([item.path, bom], as: .forgotten))
                } else {
                    postpone(item) { .forgetReceipt(key: $0, packageID: packageID) }
                }

            case .file, .folder, .bundle, .symlink:
                guard case .ready(let target, let survey) = preparations[item.id] else {
                    if case .settled(let status) = preparations[item.id] { record(item, status) }
                    continue
                }
                let isAudioUnit = target.name.hasSuffix(".component")
                // A daemon's plist always goes through root, so that the daemon is unloaded in the
                // same step and only once its plist is really gone.
                var service: String?
                if case .launchJob(let label, true) = item.detail, !isFixture { service = label }
                if service == nil {
                    switch Self.removeDirectly(target, survey: survey, mode: mode, uid: environment.uid) {
                    case .done(let status, let stamp):
                        record(item, status, stamp: stamp)
                        if isAudioUnit { removedAudioUnit = true }
                        continue
                    case .failed(let failure):
                        record(item, .failed(failure))
                        continue
                    case .needsAdmin:
                        break
                    }
                }
                if isAudioUnit { removedAudioUnit = true }
                switch mode {
                case .permanent:
                    postpone(item, beforeProcesses: service != nil) {
                        .delete(key: $0, parent: target.parent, name: target.name, service: service)
                    }
                case .trash:
                    switch trashFolder(for: target) {
                    case .success(let trash):
                        postpone(item, beforeProcesses: service != nil) {
                            .trash(key: $0, parent: target.parent, name: target.name, trashFolder: trash, service: service)
                        }
                    case .failure(let problem):
                        record(item, .failed(.message(problem.text)))
                    }
                }
            }
        }

        if !keyed.isEmpty {
            if removedAudioUnit && !isFixture { steps.append(.refreshAudioUnits) }
            progress?(RemovalProgress(phase: .waitingForAdministrator, completed: ordered.count - keyed.count,
                                      total: ordered.count, currentName: ""))
            let results = await runPrivileged(serviceSteps + steps)
            for (key, item) in keyed {
                switch results {
                case .cancelled:
                    record(item, .cancelled)
                case .unavailable:
                    record(item, .failed(.adminUnavailable), admin: true)
                case .failed(let message):
                    record(item, .failed(.message(message)), admin: true)
                case .completed(let byKey):
                    let status = Self.status(for: item, result: byKey[key], mode: mode)
                    var stamp: TrashStamp?
                    if case .trashed(let location?) = status { stamp = TrashStamp(path: location) }
                    record(item, status, admin: true, stamp: stamp)
                }
            }
        }
        if removedAudioUnit && !isFixture {
            // The user's own registrar; launchd starts a fresh one that rescans the plug-in folders.
            Shell.run("/usr/bin/killall", ["-9", "AudioComponentRegistrar"])
        }
        for agent in unloadedAgents where !(outcomes[agent.id]?.succeeded ?? false) {
            if Presence(path: agent.plist) == .present {
                Shell.run("/bin/launchctl", ["bootstrap", "gui/\(environment.uid)", agent.plist])
            }
        }

        // A program still loaded elsewhere, such as a plug-in inside a running host, may write
        // its files straight back. Catch that here instead of leaving the user to find out later.
        progress?(RemovalProgress(phase: .verifying, completed: ordered.count, total: ordered.count, currentName: ""))
        let removedFromDisk = outcomes.values.filter {
            switch $0.status {
            case .trashed, .deleted: true
            default: false
            }
        }
        if !removedFromDisk.isEmpty {
            try? await Task.sleep(for: settleDelay)
            for outcome in removedFromDisk where Presence(path: outcome.path) == .present {
                outcomes[outcome.id]?.status = .reappeared
            }
        }

        return RemovalReport(mode: mode, date: Date(), outcomes: ordered.compactMap { outcomes[$0.id] })
    }

    // MARK: Preparation

    private enum Preparation {
        case ready(RemovalTarget, TreeSurvey)
        /// Decided before anything was touched.
        case settled(RemovalOutcome.Status)
    }

    /// Whatever the list says, the folders macOS is built on stay where they are, however their
    /// path is written or reached, and so does everything outside the machine this remover was
    /// given and everything the system itself has marked as not to be removed, at any depth.
    private func prepare(_ item: FoundItem, placement: PlacementResolver, realPlacement: PlacementResolver) -> Preparation {
        switch RemovalTarget.resolve(item.path, placement: placement, realPlacement: realPlacement) {
        case .refused:
            return .settled(.failed(.protectedLocation))
        case .absent:
            return .settled(.alreadyGone)
        case .unreadable(let code):
            return .settled(.failed(.message(String(cString: strerror(code)))))
        case .found(let target):
            if Presence(path: target.path) == .absent { return .settled(.alreadyGone) }
            let survey = TreeSurvey.of(target.path, uid: environment.uid)
            if survey.hasSystemLock { return .settled(.failed(.protectedLocation)) }
            return .ready(target, survey)
        }
    }

    // MARK: Direct removal

    private enum DirectResult {
        case done(RemovalOutcome.Status, TrashStamp?)
        case needsAdmin
        case failed(RemovalFailure)
    }

    private static func removeDirectly(_ target: RemovalTarget, survey: TreeSurvey, mode: RemovalMode,
                                       uid: uid_t) -> DirectResult {
        let attempt = attemptRemoval(target.path, mode: mode)
        guard case .needsAdmin = attempt else { return attempt }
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
                return inside.hasSystemLock ? .failed(.protectedLocation) : .needsAdmin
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

    /// Signals `pid` only while it is still the process the scan saw, the same program started at
    /// the same moment, and checks that again before every signal: process numbers are reused.
    private static func terminate(_ pid: pid_t, path: String, started: UInt64?) -> TerminationResult {
        func isTheOneFound() -> Bool {
            Processes.executablePath(of: pid) == path && (started == nil || Processes.startTime(of: pid) == started)
        }
        guard isTheOneFound() else { return .gone }
        if kill(pid, SIGTERM) != 0 {
            return errno == EPERM ? .notPermitted : .gone
        }
        for _ in 0..<30 where isTheOneFound() {
            usleep(100_000)
        }
        if isTheOneFound() {
            kill(pid, SIGKILL)
            for _ in 0..<10 where isTheOneFound() {
                usleep(50_000)
            }
        }
        return isTheOneFound() ? .survived : .stopped
    }

    /// A fixture's receipts and volumes are plain files. They go only while they really are inside
    /// the fixture: a link on the way must not take a file of the real machine along.
    private func discardFixtureFiles(_ paths: [String], as status: RemovalOutcome.Status) -> RemovalOutcome.Status {
        let root = environment.resolvingLinks.systemRoot
        let rootKey = PathText.normalizedKey(root) ?? PathText.key(root)
        for path in paths {
            guard let clean = PathText.normalized(path) else { return .failed(.protectedLocation) }
            guard let resolved = realpath((clean as NSString).deletingLastPathComponent, nil) else {
                if errno == ENOENT || errno == ENOTDIR { continue }
                return .failed(.message(String(cString: strerror(errno))))
            }
            let parent = String(cString: resolved)
            free(resolved)
            guard PathText.key(parent + "/").hasPrefix(rootKey + "/") else { return .failed(.protectedLocation) }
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

    // MARK: Privileged work

    private enum PrivilegedResult {
        case completed([Int: PrivilegedScript.StepResult])
        case cancelled
        case unavailable
        case failed(String)
    }

    private func runPrivileged(_ steps: [PrivilegedScript.Step]) async -> PrivilegedResult {
        guard let elevator else { return .unavailable }
        let script = PrivilegedScript(steps: steps, uid: environment.uid).render()
        do {
            return .completed(PrivilegedScript.parse(try await elevator.runAsRoot(script: script)))
        } catch ElevationError.cancelled {
            return .cancelled
        } catch ElevationError.failed(let message) {
            return .failed(message)
        } catch {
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
}
