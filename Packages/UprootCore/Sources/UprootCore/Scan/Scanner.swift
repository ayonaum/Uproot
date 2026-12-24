import Foundation
import os

/// How far a running scan has got.
public struct ScanProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        /// Walking folders and matching names.
        case files
        /// Looking for the bundle identifiers of what was found.
        case identifiers
        /// Reading installer receipts.
        case packages
        /// Checking launch jobs, links, volumes and processes.
        case services
        case finishing
    }

    public var stage: Stage = .files
    public var entriesScanned = 0
    public var hitsFound = 0
    public var currentPath = ""
    /// Names of the latest matches, newest last.
    public var recentNames: [String] = []

    public init() {}
}

/// A part of a scan whose duration `ScanResult.timings` reports, to show where the time goes.
public enum ScanStep: String, Sendable, CaseIterable {
    /// Listing the mounted volumes and making sure each one answers.
    case volumes
    /// Walking folders and matching names.
    case walk
    /// Launch jobs, processes, receipts and disk images, read on other threads while the walk runs.
    case sources
    /// What the scan waited after the walk for `sources` to finish.
    case sourcesWait
    /// Reading the bundle identifiers of the found programs and looking them up.
    case identifiers
    /// Judging the installer receipts.
    case receipts
    /// Reading what the matching packages installed, with `lsbom`.
    case payloads
    /// Turning matches into items.
    case assembly
    case launchJobs
    case links
    case volumeItems
    case processes
    /// Nesting, vendor folders and sorting.
    case finishing
}

/// How long one part of a scan took.
public struct ScanTiming: Sendable, Equatable {
    public var step: ScanStep
    public var seconds: TimeInterval
}

public struct ScanResult: Sendable {
    public var query: SearchQuery
    public var items: [FoundItem]
    /// Bundle identifiers read from the found programs and searched for as well.
    public var identifiers: [String]
    public var entriesScanned: Int
    public var duration: TimeInterval
    /// Folders the scan was not allowed to read, capped to a sample.
    public var unreadableSample: [String]
    public var unreadableCount: Int
    public var wasCancelled: Bool
    /// How long each part took, in the order the parts ran.
    public var timings: [ScanTiming] = []
    /// The walk stopped after `ScanResult.hitLimit` matches: the list is a part of what is there.
    public var reachedHitLimit = false
    /// Mount points of volumes that did not answer in time; the scan left them out.
    public var unresponsiveVolumes: [String] = []
    /// A quick look after a removal (`Scanner.recheck`) rather than a walk of the whole disk.
    public var isRecheck = false
    /// The names the walk matched, before identifiers and receipts added to them.
    /// `Scanner.recheck` starts from these instead of walking the whole disk again.
    var walkHits: [String: RawHit] = [:]

    /// Matches beyond which the walk stops. A file search for "log" can match hundreds of
    /// thousands of names; nobody reads such a list, and building it would only eat memory.
    public static let hitLimit = 20_000

    public static func empty(for query: SearchQuery) -> ScanResult {
        ScanResult(query: query, items: [], identifiers: [], entriesScanned: 0, duration: 0,
                   unreadableSample: [], unreadableCount: 0, wasCancelled: false)
    }
}

/// Settings of a scan that tests change; the app always uses the defaults.
struct ScanTuning: Sendable {
    /// How long the mounted volumes may take, together, to show what lies at their top.
    var volumeTimeout: Duration = .seconds(2)
    /// Reads a volume; a test puts in one that never answers.
    var describeVolume: (@Sendable (_ mountPoint: String, _ environment: ScanEnvironment) -> MountedVolume?)?
    var hitLimit = ScanResult.hitLimit
}

/// Finds everything on the machine that belongs to a program.
public struct Scanner: Sendable {
    public let environment: ScanEnvironment
    /// Tells Apple's own downloadable apps from copies; see `AppleSignatureCheck`.
    let appleSignature: AppleSignatureCheck
    let tuning: ScanTuning
    /// Folders read by earlier scans of this session, to skip reading them again if unchanged.
    let directoryCache: DirectoryCache?

    public init(environment: ScanEnvironment = .current, directoryCache: DirectoryCache? = nil) {
        self.init(environment: environment, appleSignature: CodeSignature.isApplesOwnApp, directoryCache: directoryCache)
    }

    /// For tests: the apps of a fixture cannot carry Apple's signature, so a test says which do.
    init(environment: ScanEnvironment, appleSignature: @escaping AppleSignatureCheck, tuning: ScanTuning = ScanTuning(),
         directoryCache: DirectoryCache? = nil) {
        self.environment = environment
        self.appleSignature = appleSignature
        self.tuning = tuning
        self.directoryCache = directoryCache
    }

    /// Runs a scan off the calling task. Cancelling the task stops the scan and returns what was found so far.
    public func scan(_ query: SearchQuery, progress: (@Sendable (ScanProgress) -> Void)? = nil) async -> ScanResult {
        await run(ScanRun(query: query, environment: environment, appleSignature: appleSignature, tuning: tuning,
                          cache: directoryCache, start: .everything, progress: progress))
    }

    /// Looks again after a removal without walking the whole disk.
    ///
    /// The earlier walk's matches that are still on disk are kept, and only the folders that held
    /// the removed items are read again, the way the full walk would read them, a few levels deep:
    /// that is where a program still running puts its files back. Identifiers, receipts, launch
    /// jobs, links, volumes and processes are looked at afresh, as in a full scan. Something new
    /// elsewhere on the disk is not seen; a full `scan` finds it.
    public func recheck(_ previous: ScanResult, removed: [FoundItem],
                        progress: (@Sendable (ScanProgress) -> Void)? = nil) async -> ScanResult {
        // Without the earlier matches there is nothing to start from but the whole disk. A walk
        // that stopped early, cancelled or at the match limit, did not see everything either.
        guard !previous.walkHits.isEmpty || previous.items.isEmpty, !previous.wasCancelled, !previous.reachedHitLimit else {
            return await scan(previous.query, progress: progress)
        }
        let folders = Set(removed.filter(\.isOnDisk).map { ($0.path as NSString).deletingLastPathComponent })
        return await run(ScanRun(query: previous.query, environment: environment, appleSignature: appleSignature,
                                 tuning: tuning, cache: directoryCache, start: .recheck(hits: previous.walkHits, folders: folders.sorted()),
                                 progress: progress))
    }

    private func run(_ run: ScanRun) async -> ScanResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(returning: run.execute())
                }
            }
        } onCancel: {
            run.cancel()
        }
    }
}

/// One scan from start to finish.
final class ScanRun: @unchecked Sendable {
    /// Where the walk begins.
    enum Start: Sendable {
        /// Every root of the disk.
        case everything
        /// The earlier walk's matches, and the folders a removal took things out of.
        case recheck(hits: [String: RawHit], folders: [String])
    }

    private struct Shared {
        var walker: ParallelWalker?
        var collector: HitCollector?
        var cancelled = false
        var stage = ScanProgress.Stage.files
        var entries = 0
    }

    /// What the scan reads besides names on disk. None of it depends on what the walk finds, so it
    /// is read on other threads while the walk runs.
    private struct Sources: Sendable {
        var launchJobs: [LaunchJob] = []
        var processes: [RunningProcess] = []
        var packageIDs: [String] = []
        var diskImages: [String: String] = [:]
    }

    private let query: SearchQuery
    private let env: ScanEnvironment
    private let appleSignature: AppleSignatureCheck
    private let tuning: ScanTuning
    private let cache: DirectoryCache?
    private let start: Start
    private let progress: (@Sendable (ScanProgress) -> Void)?
    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    /// Only the scan's own thread adds to this; the sources' threads hand their times over at the end.
    private var timings: [ScanTiming] = []

    private static let logger = Logger(subsystem: "app.uproot.Uproot", category: "scan")
    /// Each step shows as an interval in Instruments → Points of Interest.
    private static let signposter = OSSignposter(subsystem: "app.uproot.Uproot", category: .pointsOfInterest)

    init(query: SearchQuery, environment: ScanEnvironment, appleSignature: @escaping AppleSignatureCheck,
         tuning: ScanTuning, cache: DirectoryCache?, start: Start, progress: (@Sendable (ScanProgress) -> Void)?) {
        self.query = query
        self.env = environment
        self.appleSignature = appleSignature
        self.tuning = tuning
        self.cache = cache
        self.start = start
        self.progress = progress
    }

    func cancel() {
        let walker = shared.withLock { state -> ParallelWalker? in
            state.cancelled = true
            return state.walker
        }
        walker?.cancel()
    }

    private var isCancelled: Bool { shared.withLock { $0.cancelled } }

    func execute() -> ScanResult {
        // Reading folders, Info.plist files and receipts on this thread must not download what
        // "Optimize Mac Storage" left in iCloud either: without a network the scan would wait.
        CloudPlaceholders.leftInTheCloud { run() }
    }

    private func run() -> ScanResult {
        let started = Date()
        let terms = query.termSet()
        guard !terms.products.isEmpty else { return .empty(for: query) }
        let fileSearch = query.target == .files
        let isRecheck: Bool = if case .recheck = start { true } else { false }
        Self.logger.info("Scan started: \(terms.products.count) product terms, \(terms.vendors.count) vendor terms, files: \(fileSearch), recheck: \(isRecheck)")

        // A file search looks at volumes only when it is to walk them.
        let needsVolumes = !fileSearch || query.options.includeExternalVolumes
        let (volumes, silentVolumes) = timed(.volumes) { needsVolumes ? mountedVolumes() : ([], []) }
        for mountPoint in silentVolumes {
            Self.logger.error("Volume did not answer in time and was left out: \(mountPoint, privacy: .private)")
        }
        let layout = ScanLayout(environment: env, options: query.options, externalVolumes: volumes.map(\.mountPoint))
        let resolver = PlacementResolver(environment: env)
        // One reading of each Info.plist serves the identifiers, the Apple check and the items.
        let bundleInfo = BundleInfoCache()
        // Enough matches stop the walk, not the scan: what was found is still judged in full.
        let collector = HitCollector(terms: terms, layout: layout, placement: resolver, options: query.options,
                                     excludes: query.excludes, listsInsideMatches: fileSearch,
                                     hitLimit: tuning.hitLimit) { [weak self] in
            self?.shared.withLock { $0.walker }?.cancel()
        }
        let walker = ParallelWalker(cache: cache, visit: collector.visit, onUnreadable: collector.noteUnreadable)
        shared.withLock {
            $0.walker = walker
            $0.collector = collector
        }

        let timer = startProgressTimer()
        defer { timer?.cancel() }

        // What does not depend on the names found is read while the walk runs.
        let receipts = Receipts(environment: env, placement: resolver)
        let sources = fileSearch ? nil : startReadingSources(volumes: volumes, receipts: receipts, collector: collector)

        // 1. Names on disk.
        var carried: [String: RawHit] = [:]
        var roots = layout.roots
        if case .recheck(let hits, let folders) = start {
            // What the earlier walk matched and is still there needs no second walk to be found.
            carried = hits.filter { var info = stat(); return lstat($0.key, &info) == 0 }
            roots = folders.compactMap { walkStart(for: $0, layout: layout, collector: collector) }
        }
        timed(.walk) { if !isCancelled { walker.run(roots: roots) } }
        let entries = walker.snapshot.entriesVisited
        shared.withLock { $0.entries = entries }
        var hits = carried.merging(collector.hits) { _, fresh in fresh }
        let walkHits = hits
        var identifiers: [String] = []

        func result(_ items: [FoundItem], cancelled: Bool) -> ScanResult {
            let unreadable = collector.unreadable
            var result = ScanResult(query: query, items: items, identifiers: identifiers, entriesScanned: entries,
                                    duration: Date().timeIntervalSince(started), unreadableSample: unreadable.sample,
                                    unreadableCount: unreadable.count, wasCancelled: cancelled)
            result.timings = timings
            result.unresponsiveVolumes = silentVolumes
            result.isRecheck = isRecheck
            result.walkHits = walkHits
            result.reachedHitLimit = collector.limitReached
            if result.reachedHitLimit { Self.logger.info("The walk stopped at \(self.tuning.hitLimit) matches") }
            if unreadable.count > 0 { Self.logger.info("Could not read \(unreadable.count) folders") }
            Self.logger.info("Scan \(cancelled ? "cancelled" : "finished", privacy: .public): \(entries) entries, \(items.count) items in \(result.duration, format: .fixed(precision: 2)) s")
            return result
        }

        if fileSearch && !isCancelled {
            // Files by name: the walk is the whole search.
            setStage(.finishing)
            var assembler = Assembler(environment: env, resolver: resolver, terms: terms, fileSearch: true,
                                      bundleInfo: bundleInfo)
            let items = timed(.finishing) { () -> [FoundItem] in
                assembler.add(hits: hits)
                return assembler.finish()
            }
            return result(items, cancelled: false)
        }

        if !isCancelled, let sources {
            let read = timed(.sourcesWait) { sources.wait() }
            timings.append(ScanTiming(step: .sources, seconds: read.seconds))

            // 2. Bundle identifiers of the found programs, looked up where macOS files things by identifier.
            setStage(.identifiers)
            let found = timed(.identifiers) { () -> [BundleInspector.FoundIdentifier] in
                let found = BundleInspector.identifiers(of: Array(hits.values), resolver: resolver, products: terms.products,
                                                        cache: bundleInfo)
                if !found.isEmpty {
                    lookUp(trusted: Self.terms(found.filter(\.namesProduct)), other: Self.terms(found.filter { !$0.namesProduct }),
                           layout: layout, resolver: resolver, collector: collector, into: &hits)
                }
                return found
            }
            identifiers = found.map(\.identifier)
            let trustedTerms = Self.terms(found.filter(\.namesProduct))

            // 3. Installer receipts and what their packages put on disk. An identifier that does not
            // name the product vouches for nothing here: not a package, not a launch job.
            setStage(.packages)
            let allTerms = TermSet(products: terms.products + trustedTerms, vendors: terms.vendors)
            let removableApple = BundleInspector.removableAppleIdentifiers(of: Array(hits.values), environment: env,
                                                                           isSignedByApple: appleSignature,
                                                                           cache: bundleInfo)
            var assembler = Assembler(environment: env, resolver: resolver, terms: allTerms,
                                      removableAppleIdentifiers: removableApple, bundleInfo: bundleInfo)
            let receiptItems = scanReceipts(read.value.packageIDs, terms: allTerms, receipts: receipts, resolver: resolver,
                                            collector: collector, hits: &hits)

            // 4. Items for everything matched by name, then what hangs off them.
            setStage(.services)
            timed(.assembly) {
                assembler.add(hits: hits)
                assembler.add(items: receiptItems)
            }
            timed(.launchJobs) {
                addLaunchJobs(read.value.launchJobs, to: &assembler, identifiers: trustedTerms.map(\.text), collector: collector)
            }
            timed(.links) { addLinks(to: &assembler, collector: collector) }
            timed(.volumeItems) {
                addVolumes(volumes, images: read.value.diskImages, terms: terms, to: &assembler, collector: collector)
            }
            if env.systemRoot.isEmpty {
                timed(.processes) {
                    addProcesses(read.value.processes, terms: terms, to: &assembler, collector: collector)
                }
            }

            setStage(.finishing)
            let items = timed(.finishing) { assembler.finish() }
            reportProgress()
            // Stopped after the walk, the list is whole but some payloads may not have been read.
            return result(items, cancelled: isCancelled)
        }

        // Cancelled: hand back what the walk had found, judged by name only.
        identifiers = []
        var assembler = Assembler(environment: env, resolver: resolver, terms: terms, fileSearch: fileSearch,
                                  bundleInfo: bundleInfo)
        assembler.add(hits: hits)
        return result(assembler.finish(), cancelled: true)
    }

    private static func terms(_ found: [BundleInspector.FoundIdentifier]) -> [SearchTerm] {
        found.compactMap { SearchTerm($0.identifier, role: .identifier) }
    }

    // MARK: Timing

    /// Runs one step and notes how long it took.
    private func timed<Value>(_ step: ScanStep, _ body: () throws -> Value) rethrows -> Value {
        let interval = Self.signposter.beginInterval("Scan step", id: Self.signposter.makeSignpostID(), "\(step.rawValue)")
        let clock = ContinuousClock()
        let began = clock.now
        defer {
            timings.append(ScanTiming(step: step, seconds: Self.seconds(clock.now - began)))
            Self.signposter.endInterval("Scan step", interval)
        }
        return try body()
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let parts = duration.components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }

    // MARK: Progress

    private func setStage(_ stage: ScanProgress.Stage) {
        shared.withLock { $0.stage = stage }
        reportProgress()
    }

    private func reportProgress() {
        guard let progress else { return }
        let state = shared.withLock { $0 }
        var value = ScanProgress()
        value.stage = state.stage
        if let walker = state.walker {
            let snapshot = walker.snapshot
            value.entriesScanned = snapshot.entriesVisited
            value.currentPath = state.stage == .files ? snapshot.currentPath : ""
        }
        if let collector = state.collector {
            value.hitsFound = collector.hitCount
            value.recentNames = collector.recentNames
        }
        progress(value)
    }

    private func startProgressTimer() -> DispatchSourceTimer? {
        guard progress != nil else { return nil }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(80), repeating: .milliseconds(120))
        timer.setEventHandler { [weak self] in self?.reportProgress() }
        timer.resume()
        return timer
    }

    // MARK: Volumes and other sources

    /// The local volumes that answered in time, with what lies at their top, and the ones that did not.
    private func mountedVolumes() -> (answered: [MountedVolume], silent: [String]) {
        let env = self.env
        let describe = tuning.describeVolume ?? { Volumes.describe(mountPoint: $0, environment: $1) }
        return Volumes.probe(Volumes.mountPoints(environment: env), timeout: tuning.volumeTimeout) { describe($0, env) }
    }

    /// Something read on a pool thread while the scan goes on, and how long the reading took.
    private final class Pending<Value: Sendable>: @unchecked Sendable {
        private let group = DispatchGroup()
        private let state: OSAllocatedUnfairLock<(value: Value, seconds: TimeInterval)>

        init(empty: Value, _ read: @escaping @Sendable () -> Value) {
            state = OSAllocatedUnfairLock(initialState: (empty, 0))
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let clock = ContinuousClock()
                let began = clock.now
                let value = CloudPlaceholders.leftInTheCloud { read() }
                let elapsed = ScanRun.seconds(clock.now - began)
                state.withLock { $0 = (value, elapsed) }
                group.leave()
            }
        }

        func wait() -> (value: Value, seconds: TimeInterval) {
            group.wait()
            return state.withLock { $0 }
        }
    }

    /// The sources being read; `wait` hands them over once all are in.
    private struct PendingSources: Sendable {
        var launchJobs: Pending<[LaunchJob]>
        var packageIDs: Pending<[String]>
        var processes: Pending<[RunningProcess]>?
        var diskImages: Pending<[String: String]>?

        /// The sources, and how long the slowest of them took to read.
        func wait() -> (value: Sources, seconds: TimeInterval) {
            let jobs = launchJobs.wait(), ids = packageIDs.wait()
            let running = processes?.wait(), images = diskImages?.wait()
            let sources = Sources(launchJobs: jobs.value, processes: running?.value ?? [], packageIDs: ids.value,
                                  diskImages: images?.value ?? [:])
            return (sources, max(jobs.seconds, ids.seconds, running?.seconds ?? 0, images?.seconds ?? 0))
        }
    }

    private func startReadingSources(volumes: [MountedVolume], receipts: Receipts,
                                     collector: HitCollector) -> PendingSources {
        let env = self.env
        // A fixture has neither processes nor attached images of its own.
        let isRealMachine = env.systemRoot.isEmpty
        return PendingSources(
            launchJobs: Pending(empty: []) { LaunchJobs.all(environment: env, unreadable: collector.noteUnreadable) },
            packageIDs: Pending(empty: []) { receipts.packageIDs(unreadable: collector.noteUnreadable) },
            processes: isRealMachine ? Pending(empty: []) { Processes.all() } : nil,
            diskImages: isRealMachine && !volumes.isEmpty ? Pending(empty: [:]) { Volumes.diskImages() } : nil)
    }

    // MARK: Recheck

    /// The directory the full walk would have opened at `folder`: the same depth left, the same
    /// vendor folder and bundle above it, found by asking the collector about every folder on the
    /// way down, as the walk does. Nil when the full walk never reads that folder, for example
    /// one inside a matched product or a bundle, or one the scan stays out of.
    private func walkStart(for folder: String, layout: ScanLayout, collector: HitCollector) -> WalkDirectory? {
        let containing = layout.roots.filter { root in
            folder == root.path || folder.utf8.starts(with: (root.path.hasSuffix("/") ? root.path : root.path + "/").utf8)
        }
        guard var directory = containing.max(by: { $0.path.utf8.count < $1.path.utf8.count }) else { return nil }
        // The full walk opens every folder below a root without following links; a folder put back
        // as a link to somewhere else is not read here either. A folder gone since then is not read at all.
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        let isRoot = folder == directory.path
        let rest = folder.utf8.dropFirst(directory.path.utf8.count)
        var scratch = [UInt8]()
        for component in rest.split(separator: UInt8(ascii: "/")) {
            let name = Array(component)
            let next = name.withUnsafeBufferPointer { bytes in
                collector.visit(parent: directory, name: bytes, type: .directory, scratch: &scratch)
            }
            guard let next else { return nil }
            directory = next
        }
        // A few levels are where a program puts its files back; deeper is what a full scan is for.
        directory.remainingDepth = min(directory.remainingDepth, 3)
        directory.device = isRoot ? 0 : info.st_dev
        directory.expectedInode = isRoot ? nil : info.st_ino
        return directory
    }

    // MARK: Identifiers

    /// Reads the folders macOS keys by bundle identifier and keeps entries named after a found bundle.
    ///
    /// `trusted` identifiers name the product; what they find is judged like any match. What the
    /// `other` identifiers find is shown but never preselected, and never replaces a name match.
    private func lookUp(trusted: [SearchTerm], other: [SearchTerm], layout: ScanLayout, resolver: PlacementResolver,
                        collector: HitCollector, into hits: inout [String: RawHit]) {
        var folders: [String] = []
        for library in [env.home + "/Library", env.sys("/Library")] {
            for name in ["Preferences", "Preferences/ByHost", "Caches", "Application Support", "Saved Application State",
                         "HTTPStorages", "WebKit", "Containers", "Group Containers", "Application Scripts", "Cookies",
                         "Logs", "LaunchAgents", "LaunchDaemons", "PrivilegedHelperTools",
                         "Application Support/CrashReporter"] {
                folders.append(library + "/" + name)
            }
        }
        folders += [env.userTemp, env.userCache].compactMap { $0 }

        for folder in folders {
            // A folder that cannot be read is counted with the others: what it holds is unknown.
            guard let names = Listing.names(atPath: folder, unreadable: collector.noteUnreadable) else { continue }
            for name in names.sorted() {
                let folded = NameFolding.fold(name)
                let trustedMatch = Self.identifierMatch(name, folded, among: trusted)
                guard let match = trustedMatch ?? Self.identifierMatch(name, folded, among: other) else { continue }
                let path = folder + "/" + name
                if collector.isExcluded(path) { continue }
                // The same guards as the walk: a standard folder, or one the scan stays out of, is
                // nobody's leftover, whatever identifier its name happens to carry.
                if resolver.isProtected(path) || layout.skippedNames.contains(name) || layout.skippedPaths.contains(path) {
                    continue
                }
                if var existing = hits[path] {
                    // An identifier match says more than a name match; let it lead.
                    if trustedMatch != nil,
                       existing.evaluation.product.map({ $0.kind < match.kind || !$0.kind.isStrong }) ?? true {
                        existing.evaluation.product = match
                        hits[path] = existing
                    }
                    continue
                }
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                let type = Self.entryType(info)
                hits[path] = RawHit(path: path, type: type,
                                    isBundle: type == .directory && Bundles.isBundle(name: name),
                                    evaluation: NameEvaluation(product: match, vendor: nil),
                                    forcedRelevance: trustedMatch == nil ? .medium : nil)
            }
        }
    }

    /// The strongest match of a name with one of the identifiers: the name is the identifier,
    /// perhaps with an extension ("com.vendor.app.plist"), or holds it whole between dots
    /// ("group.com.vendor.app"). "com.vendor.app" does not find "com.vendor.appfoo", and "co.m"
    /// does not find "com.anything".
    private static func identifierMatch(_ name: String, _ folded: FoldedName, among terms: [SearchTerm]) -> TermMatch? {
        var best: TermMatch?
        for term in terms {
            guard let match = TermMatcher.match(term, in: folded), match.kind >= .identifier,
                  BundleInspector.name(name, carries: term.text) else { continue }
            if let current = best, current.kind >= match.kind { continue }
            best = match
        }
        return best
    }

    // MARK: Receipts

    private func scanReceipts(_ packageIDs: [String], terms: TermSet, receipts: Receipts, resolver: PlacementResolver,
                              collector: HitCollector, hits: inout [String: RawHit]) -> [FoundItem] {
        let slot = Placement(category: .receipts, locationTitle: env.display(env.sys("/private/var/db/receipts")),
                             depth: 1, owner: nil, installSlot: true, nearInstallSlot: false, personal: false)
        var items: [FoundItem] = []
        var trusted: [ReceiptRecord] = []

        timed(.receipts) {
            for packageID in packageIDs {
                let evaluation = terms.evaluate(NameFolding.fold(packageID))
                guard !evaluation.isEmpty else { continue }
                var verdict = RelevanceScorer.score(.init(product: evaluation.product, vendor: evaluation.vendor, placement: slot))
                // Apple's own packages are shown, never preselected, and their payload is the system's.
                if verdict.relevance == .high, Assembler.carriesAppleIdentifier(packageID) {
                    verdict.relevance = .medium
                    verdict.reasons.append(.partOfMacOS)
                }
                let record = receipts.record(for: packageID)
                if collector.isExcluded(record.plistPath) { continue }
                items.append(FoundItem(id: "receipt:" + packageID, kind: .receipt, path: record.plistPath, name: packageID,
                                       category: .receipts, relevance: verdict.relevance, reasons: verdict.reasons,
                                       locationTitle: slot.locationTitle, needsAdmin: true,
                                       detail: .receipt(packageID: packageID, version: record.version, installed: record.installed),
                                       modified: record.installed))
                // Files of a package that clearly belongs to the product are worth showing even when
                // their own names say nothing.
                if verdict.relevance == .high { trusted.append(record) }
            }
        }

        // Each payload is a run of `lsbom`; a few at once, the rest waiting their turn.
        let payloads = timed(.payloads) { readPayloads(of: trusted, receipts: receipts) }
        for (record, payload) in zip(trusted, payloads) {
            guard let payload else {
                Self.logger.error("Could not read the payload of \(record.packageID, privacy: .private)")
                continue
            }
            for path in receipts.ownedRoots(payload: payload) {
                if collector.isExcluded(path) || resolver.isProtected(path) { continue }
                if var existing = hits[path] {
                    existing.extraReasons.append(.installedByPackage(id: record.packageID))
                    hits[path] = existing
                    continue
                }
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                let type = Self.entryType(info)
                let name = (path as NSString).lastPathComponent
                hits[path] = RawHit(path: path, type: type, isBundle: type == .directory && Bundles.isBundle(name: name),
                                    evaluation: NameEvaluation(), extraReasons: [.installedByPackage(id: record.packageID)],
                                    forcedRelevance: .medium)
            }
        }
        return items
    }

    /// Payloads in the order of `records`: nil where `lsbom` failed, empty when the scan was cancelled.
    private func readPayloads(of records: [ReceiptRecord], receipts: Receipts) -> [[String]?] {
        guard !records.isEmpty else { return [] }
        let results = OSAllocatedUnfairLock(initialState: (next: 0, payloads: [[String]?](repeating: [], count: records.count)))
        DispatchQueue.concurrentPerform(iterations: min(4, records.count)) { _ in
            CloudPlaceholders.leftInTheCloud {
                while true {
                    let index = results.withLock { state -> Int in
                        defer { state.next += 1 }
                        return state.next
                    }
                    guard index < records.count, !isCancelled else { return }
                    let payload = receipts.readPayload(of: records[index])
                    results.withLock { $0.payloads[index] = payload }
                }
            }
        }
        return results.withLock { $0.payloads }
    }

    // MARK: Derived items

    /// Launch jobs: mark the ones found by name, and add the ones that start something found.
    private func addLaunchJobs(_ jobs: [LaunchJob], to assembler: inout Assembler, identifiers: [String],
                               collector: HitCollector) {
        let known = Set(identifiers.map { $0.lowercased() })
        for job in jobs {
            let detail = ItemDetail.launchJob(label: job.label, isSystemDomain: job.isSystemDomain)
            if assembler.setDetail(detail, forPath: job.plistPath) { continue }
            if collector.isExcluded(job.plistPath) { continue }

            var reason: MatchReason?
            if let program = job.programs.first(where: { assembler.trustedItem(containing: $0) != nil }) {
                reason = .launches(path: program)
            } else if let id = job.associatedBundleIDs.first(where: { known.contains($0.lowercased()) }) {
                reason = .bundleIdentifier(id: id)
            }
            guard let reason else { continue }
            assembler.add(hit: RawHit(path: job.plistPath, type: .file, isBundle: false, evaluation: NameEvaluation(),
                                      extraReasons: [reason], forcedRelevance: .high, detail: detail))
        }
    }

    /// Command-line links such as /usr/local/bin/code that point into a found program.
    private func addLinks(to assembler: inout Assembler, collector: HitCollector) {
        let folders = [env.sys("/usr/local/bin"), env.sys("/opt/homebrew/bin"), env.home + "/bin", env.home + "/.local/bin"]
        let fileManager = FileManager.default
        for folder in folders {
            guard let names = Listing.names(atPath: folder, unreadable: collector.noteUnreadable) else { continue }
            for name in names.sorted() {
                let path = folder + "/" + name
                guard !assembler.contains(path: path), !collector.isExcluded(path),
                      let destination = try? fileManager.destinationOfSymbolicLink(atPath: path) else { continue }
                let target = destination.hasPrefix("/") ? destination : (folder as NSString).appendingPathComponent(destination)
                let resolved = (target as NSString).standardizingPath
                guard let item = assembler.trustedItem(containing: resolved) else { continue }
                assembler.add(hit: RawHit(path: path, type: .symlink, isBundle: false, evaluation: NameEvaluation(),
                                          extraReasons: [.linksTo(path: item.path)], forcedRelevance: .high))
            }
        }
    }

    /// Disk images left mounted after an install.
    private func addVolumes(_ volumes: [MountedVolume], images: [String: String], terms: TermSet,
                            to assembler: inout Assembler, collector: HitCollector) {
        for volume in volumes where !collector.isExcluded(volume.mountPoint) {
            var reasons: [MatchReason] = []
            var relevance = Relevance.low

            if let match = terms.evaluate(NameFolding.fold(volume.name)).product {
                reasons.append(RelevanceScorer.reason(for: match))
                relevance = match.kind.isStrong || match.term.isDistinctive ? .high : .medium
            }
            if let inner = volume.topNames.first(where: { terms.evaluate(NameFolding.fold($0)).product?.kind == .exact }) {
                reasons.append(.volumeContains(name: inner))
                relevance = .high
            }
            guard !reasons.isEmpty else { continue }
            // Internal partitions are not installer leftovers; never offer to eject them by default.
            if volume.isInternal { relevance = min(relevance, .medium) }

            assembler.add(item: FoundItem(id: "volume:" + volume.mountPoint, kind: .volume, path: volume.mountPoint,
                                          name: volume.name, category: .volumes, relevance: relevance, reasons: reasons,
                                          locationTitle: env.display(env.sys("/Volumes")),
                                          detail: .volume(imagePath: images[volume.mountPoint])))
        }
    }

    /// Processes running out of something found, or named exactly like the product.
    private func addProcesses(_ processes: [RunningProcess], terms: TermSet, to assembler: inout Assembler,
                              collector: HitCollector) {
        // What macOS itself runs is not a leftover, whatever it is called: stopping "WindowServer"
        // or "loginwindow" would end the session. A program the user excluded by a word of its
        // path is not stopped either, or excluding "Helper" would still kill the helper. The list
        // was read while the walk ran; a process that ended since then is found gone at removal.
        for process in processes where !Processes.isPartOfMacOS(process) && !collector.isExcluded(process.executablePath) {
            var reason: MatchReason?
            if let item = assembler.trustedItem(containing: process.executablePath) {
                reason = .runsFrom(path: item.path)
            } else if let match = terms.evaluate(NameFolding.fold(process.name)).product, match.kind == .exact {
                reason = RelevanceScorer.reason(for: match)
            }
            guard let reason else { continue }
            assembler.add(item: FoundItem(id: "pid:\(process.pid)", kind: .process, path: process.executablePath,
                                          name: process.name, category: .processes, relevance: .high, reasons: [reason],
                                          locationTitle: env.display((process.executablePath as NSString).deletingLastPathComponent),
                                          needsAdmin: process.uid != env.uid,
                                          detail: .process(pid: process.pid, ownedByCurrentUser: process.uid == env.uid,
                                                            started: process.started)))
        }
    }

    static func entryType(_ info: stat) -> EntryType {
        switch info.st_mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFREG: .file
        case S_IFLNK: .symlink
        default: .other
        }
    }
}
