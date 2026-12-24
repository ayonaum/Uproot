import SwiftUI
import UprootCore

/// What a section header shows. It leaves the section's rows out: the list compares rows when
/// it redraws, and comparing a header holding 20 000 rows would cost as much as the list itself.
struct SectionHeader: Identifiable, Equatable {
    var id: String
    var kind: ResultSection.Kind
    var rowCount: Int
    /// The section's top-level items, which its check box and its size stand for.
    var topLevelIDs: [String]

    init(_ section: ResultSection) {
        id = section.id
        kind = section.kind
        rowCount = section.rows.count
        topLevelIDs = section.rows.filter { $0.depth == 0 }.map(\.id)
    }

    var isDoubtful: Bool {
        if case .doubtful = kind { true } else { false }
    }
}

/// One line of the result list as drawn: the list is flat, sections are rows like any other.
enum DisplayRow: Identifiable, Equatable {
    case header(SectionHeader)
    case item(ResultRow)
    /// The line that separates likely matches from doubtful ones.
    case doubtfulDivider(count: Int)

    var id: String {
        switch self {
        case .header(let header): "header:" + header.id
        case .item(let row): row.id
        case .doubtfulDivider: "doubtful-divider"
        }
    }
}

/// A removal from the moment the user asks for it until they close the summary.
@MainActor @Observable
final class RemovalSession: Identifiable {
    enum Stage: Equatable {
        case confirming
        case running
        case finished
    }

    /// What a fresh scan found after the removal.
    enum Verification: Equatable {
        /// `thorough`: a full scan of the disk rather than the quick look at the folders the removal touched.
        case checking(thorough: Bool)
        /// `sure`: items that clearly belong to the product; `toReview`: items left for the user to judge.
        case done(sure: Int, toReview: Int, thorough: Bool)
        /// The user stopped the search; the list shows what it was before.
        case stopped
    }

    let id = UUID()
    private(set) var items: [FoundItem]
    var mode: RemovalMode
    var stage = Stage.confirming
    var progress: RemovalProgress?
    var report: RemovalReport?
    var verification: Verification?

    init(items: [FoundItem], mode: RemovalMode) {
        self.items = items
        self.mode = mode
    }

    /// Fills in sizes that had not been measured when the user asked for the removal.
    func measureMissingSizes() async {
        let unmeasured = items.filter { $0.isOnDisk && $0.size == nil }
        guard !unmeasured.isEmpty else { return }
        // A folder read only in part still counts with what could be read.
        let sizes = await DiskUsage.measure(unmeasured).mapValues(\.bytes)
        // One change, not one per item: each change of `items` redraws the sheet.
        var measured = items
        for index in measured.indices {
            if let size = sizes[measured[index].id] { measured[index].size = size }
        }
        items = measured
    }

    var totalSize: Int64 { items.reduce(0) { $0 + ($1.size ?? 0) } }
    var adminCount: Int { items.filter(\.needsAdmin).count }
    func count(of kind: ItemKind) -> Int { items.filter { $0.kind == kind }.count }
}

/// Everything the window shows and does.
@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        case welcome
        case scanning
        case results
    }

    // MARK: Query

    /// A program with everything it left behind, or plain files by name.
    var target = SearchTarget.program
    var products: [String] = []
    var vendors: [String] = []
    var excludes: [String] = []
    /// Text typed into a field but not yet turned into a token.
    var productDraft = ""
    var vendorDraft = ""
    var excludeDraft = ""
    var options = ScanOptions()
    /// A short message under the query fields, such as why a search did not start.
    var notice: String?

    // MARK: Results

    private(set) var phase = Phase.welcome
    private(set) var progress = ScanProgress()
    private(set) var result: ScanResult?
    private(set) var board = ResultBoard()
    private(set) var mainSections: [ResultSection] = []
    private(set) var doubtfulSections: [ResultSection] = []
    /// The list as drawn. Kept, not computed: the list reads it on every redraw, and building
    /// 20 000 rows again for each check mark or selected row is what made long lists stutter.
    private(set) var displayRows: [DisplayRow] = []
    /// Rows in the likely sections, and the items their sizes add up from.
    private(set) var likelyCount = 0
    private var likelyTopLevelIDs: [String] = []
    var grouping: Grouping {
        didSet {
            UserDefaults.standard.set(grouping.rawValue, forKey: "grouping")
            rebuildSections()
        }
    }
    var filter = "" {
        didSet {
            guard filter != oldValue else { return }
            // Every letter typed would sort through the whole list; wait for a pause in typing.
            filterTask?.cancel()
            filterTask = Task {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                rebuildSections()
            }
        }
    }
    var collapsedSections: Set<String> = [] {
        didSet { rebuildDisplayRows() }
    }
    /// Doubtful sections start collapsed; these are the ones the user opened.
    var expandedDoubtfulSections: Set<String> = [] {
        didSet { rebuildDisplayRows() }
    }
    var showsDoubtful = false {
        didSet { rebuildDisplayRows() }
    }
    /// Rows selected in the list, as opposed to rows checked for removal.
    var highlighted: Set<String> = []

    // MARK: Removal, access, history

    var removalMode: RemovalMode
    var removal: RemovalSession?
    private(set) var hasFullDiskAccess = true
    private(set) var recentQueries: [SearchQuery] = []
    private(set) var history: [HistoryEntry] = []
    /// Keep failed writes available even after the removal sheet closes.
    private(set) var unsavedEntries: Set<UUID> = []
    private(set) var savingEntries: Set<UUID> = []
    private(set) var isRestoring = false
    var showsHistory = false
    var showsOptions = false

    let environment: ScanEnvironment
    /// Running against a fixture tree instead of the real disk; see `LaunchOptions`.
    let isFixture: Bool
    private let store: HistoryStore
    private let storeQueue = DispatchQueue(label: "app.uproot.Uproot.history")
    private let launch: LaunchOptions
    /// Folders the scans of this session read, so that the next search reads only what changed.
    private let directoryCache = DirectoryCache()
    /// Gives the cache's memory back when macOS runs short of it.
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var scanTask: Task<Void, Never>?
    private var sizeTask: Task<Void, Never>?
    private var filterTask: Task<Void, Never>?
    private var scanGeneration = 0
    /// The list is long: only the rows on screen and the checked ones are measured; see `rowAppeared`.
    private var measuresOnDemand = false
    /// Rows waiting for their size in a long list, where only what is on screen or checked is measured.
    private var sizeRequests: [String] = []
    private var requestedSizes: Set<String> = []
    /// Items whose size is a lower bound: part of them could not be read.
    private(set) var partlyMeasured: Set<String> = []
    /// Items with files that "Optimize Mac Storage" keeps only in iCloud, taking no space here.
    private(set) var inCloud: Set<String> = []
    /// The search whose on-screen rows are being measured, if any. A loop left from an earlier
    /// search ends by itself; the rows of the new one must not wait for it.
    private var measuringGeneration: Int?

    init(launch: LaunchOptions = LaunchOptions()) {
        self.launch = launch
        if let root = launch.fixtureRoot {
            // The marker or the home may have changed since Launcher checked them.
            if let problem = launch.fixtureProblem {
                FileHandle.standardError.write(Data("Uproot: \(problem)\n".utf8))
                exit(2)
            }
            environment = ScanEnvironment(systemRoot: root, home: root + "/Users/tester")
            store = HistoryStore(folder: URL(fileURLWithPath: root + "/.uproot"))
            isFixture = true
        } else {
            environment = .current
            store = HistoryStore()
            isFixture = false
        }
        Texts.environment = environment
        grouping = Grouping(rawValue: UserDefaults.standard.string(forKey: "grouping") ?? "") ?? .category
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        removalMode = RemovalMode(rawValue: arguments["removalMode"] as? String ?? "") ?? .trash
        Task {
            let (queries, entries) = await accessStore { ($0.recentQueries(), $0.entries()) }
            recentQueries = queries
            mergeHistory(entries)
        }
        refreshAccess()
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [directoryCache] in directoryCache.removeAll() }
        pressure.resume()
        memoryPressure = pressure

        target = launch.target
        products = launch.products
        vendors = launch.vendors
        if launch.startScan { startScan(removeAfterScan: launch.removeAfterScan && isFixture) }
        if launch.show == "history" { showsHistory = true }
        if launch.show == "options" { showsOptions = true }
    }

    // MARK: Query

    var query: SearchQuery {
        SearchQuery(target: target, products: products, vendors: vendors, excludes: excludes, options: options)
    }

    var isScanning: Bool { phase == .scanning }

    /// The search after a removal is under way; Stop ends it.
    var isVerifying: Bool {
        if case .checking = removal?.verification { true } else { false }
    }

    /// Turns whatever is still being typed into tokens.
    func commitDrafts() {
        TokenInput.commit(&productDraft, into: &products)
        TokenInput.commit(&vendorDraft, into: &vendors)
        TokenInput.commit(&excludeDraft, into: &excludes)
    }

    func use(_ query: SearchQuery) {
        target = query.target
        products = query.products
        vendors = query.vendors
        excludes = query.excludes
        options = query.options
        productDraft = ""
        vendorDraft = ""
        excludeDraft = ""
        startScan()
    }

    func clearRecentQueries() {
        Task {
            if await accessStore({ $0.clearRecentQueries() }) {
                recentQueries = []
            } else {
                notice = "Не удалось очистить список недавних поисков."
            }
        }
    }

    // MARK: Scanning

    func startScan() {
        startScan(removeAfterScan: false)
    }

    /// Only the scan started by the launch arguments may remove its own results unattended.
    private func startScan(removeAfterScan: Bool) {
        // A removal works from the list on screen and ends with a search of its own.
        // A second search underneath it would leave the two fighting over the result.
        guard removal == nil else { return }
        commitDrafts()
        let query = query
        guard query.hasSearchableTerms else {
            notice = target == .files ? "Введите имя файла или его часть — не короче двух символов."
                                      : "Введите название программы или компании — не короче двух символов."
            return
        }
        let rejected = query.rejectedTerms
        notice = rejected.isEmpty ? nil : "Слишком короткие названия пропущены: \(rejected.joined(separator: ", "))"
        scanTask?.cancel()
        sizeTask?.cancel()
        scanGeneration += 1
        let generation = scanGeneration
        Task {
            let saved = await accessStore { $0.noteSearch(query) ? $0.recentQueries() : nil }
            guard generation == scanGeneration else { return }
            if let saved {
                recentQueries = saved
            } else {
                notice = [notice, "Не удалось сохранить недавний поиск."].compactMap { $0 }.joined(separator: " ")
            }
        }
        phase = .scanning
        progress = ScanProgress()
        scanTask = Task {
            let result = await scan(query, generation: generation)
            guard generation == scanGeneration else { return }
            apply(result)
            phase = .results
            if let filter = launch.filter { self.filter = filter }
            if launch.show == "doubtful" {
                showsDoubtful = true
                expandedDoubtfulSections = Set(doubtfulSections.map(\.id))
            }
            if launch.show == "confirm" { requestRemoval() }
            if removeAfterScan, isFixture, !Task.isCancelled {
                requestRemoval()
                performRemoval()
            }
        }
    }

    /// Stops the scan; what was found so far is shown.
    func stopScan() {
        scanTask?.cancel()
    }

    private func scan(_ query: SearchQuery, generation: Int) async -> ScanResult {
        await Scanner(environment: environment, directoryCache: directoryCache)
            .scan(query, progress: progressHandler(generation))
    }

    /// The quick look after a removal: the folders the removed items were in, not the whole disk.
    private func recheck(_ previous: ScanResult, removed: [FoundItem], generation: Int) async -> ScanResult {
        await Scanner(environment: environment, directoryCache: directoryCache)
            .recheck(previous, removed: removed, progress: progressHandler(generation))
    }

    private func progressHandler(_ generation: Int) -> @Sendable (ScanProgress) -> Void {
        { [weak self] progress in
            Task { @MainActor in
                guard let self, self.scanGeneration == generation else { return }
                self.progress = progress
            }
        }
    }

    private func apply(_ result: ScanResult) {
        self.result = result
        board = ResultBoard(items: result.items)
        filterTask?.cancel()
        filter = ""
        filterTask?.cancel()
        collapsedSections = []
        expandedDoubtfulSections = []
        showsDoubtful = false
        highlighted = []
        rebuildSections()
        measureSizes()
    }

    /// Above this many items only the rows on screen and the checked ones are measured: measuring
    /// tens of thousands of files of a file search would keep the disk busy for nothing.
    static let measureEverythingLimit = 5_000

    /// Sizes take longer than the scan; fill them in afterwards, surest items first.
    private func measureSizes() {
        sizeTask?.cancel()
        sizeRequests = []
        requestedSizes = []
        if board.items.allSatisfy({ $0.size == nil }) {
            partlyMeasured = []
            inCloud = []
        }
        let onDisk = board.items.filter { $0.isOnDisk && $0.size == nil }
        // Decided once per list, and the same rule for the rows that come on screen.
        measuresOnDemand = onDisk.count > Self.measureEverythingLimit
        let wanted = measuresOnDemand ? onDisk.filter { board.checked.contains($0.id) } : onDisk
        let generation = scanGeneration
        let chunks = Self.chunks(of: wanted, size: max(40, wanted.count / 50))
        sizeTask = Task {
            // A chunk of sizes changes every row on screen; apply them a few times a second, not 50 times in a row.
            var pending: [String: Int64] = [:]
            var lastApplied = ContinuousClock.now
            for chunk in chunks {
                guard let sizes = await measure(chunk, generation: generation), !Task.isCancelled else { return }
                pending.merge(sizes) { _, new in new }
                if ContinuousClock.now - lastApplied >= .milliseconds(250) {
                    board.applySizes(pending)
                    pending = [:]
                    lastApplied = .now
                }
            }
            if !pending.isEmpty { board.applySizes(pending) }
        }
    }

    /// Whole trees in each chunk, surest trees first. A folder and what was found inside it are
    /// then measured together, in one pass over the folder, instead of once for each.
    private static func chunks(of items: [FoundItem], size: Int) -> [[FoundItem]] {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var trees: [String: [FoundItem]] = [:]
        var best: [String: Relevance] = [:]
        var order: [String] = []
        for item in items {
            var top = item
            while let parent = top.parentID, let above = byID[parent] { top = above }
            if trees[top.id] == nil { order.append(top.id) }
            trees[top.id, default: []].append(item)
            best[top.id] = max(best[top.id] ?? .low, item.relevance)
        }
        // Stable, so that trees of equal standing keep the list's order.
        let sorted = order.enumerated().sorted { lhs, rhs in
            let left = best[lhs.element] ?? .low, right = best[rhs.element] ?? .low
            return left != right ? left > right : lhs.offset < rhs.offset
        }.map(\.element)
        var chunks: [[FoundItem]] = []
        var current: [FoundItem] = []
        for id in sorted {
            current += trees[id] ?? []
            if current.count >= size {
                chunks.append(current)
                current = []
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// A row of a long list came on screen: measure it, together with the others that did.
    func rowAppeared(_ id: String) {
        guard measuresOnDemand, let item = board.item(id), item.isOnDisk,
              item.size == nil, requestedSizes.insert(id).inserted else { return }
        sizeRequests.append(id)
        guard measuringGeneration != scanGeneration else { return }
        let generation = scanGeneration
        measuringGeneration = generation
        Task {
            defer { if measuringGeneration == generation { measuringGeneration = nil } }
            while !sizeRequests.isEmpty, generation == scanGeneration {
                // A short pause gathers the rows of one scroll into one measurement.
                try? await Task.sleep(for: .milliseconds(250))
                let batch = sizeRequests.prefix(200).compactMap { board.item($0) }
                sizeRequests.removeFirst(min(200, sizeRequests.count))
                guard let sizes = await measure(batch, generation: generation) else { return }
                board.applySizes(sizes)
            }
        }
    }

    /// Sizes of `items`, noting which are only a lower bound and which are kept in iCloud; nil
    /// when the measuring was cancelled or the list is another search's by now, so that what it
    /// found cannot mark the rows of the new list.
    private func measure(_ items: [FoundItem], generation: Int) async -> [String: Int64]? {
        let measured = await DiskUsage.measure(items)
        guard generation == scanGeneration, !Task.isCancelled else { return nil }
        for (id, measurement) in measured {
            if measurement.isComplete { partlyMeasured.remove(id) } else { partlyMeasured.insert(id) }
            if measurement.hasCloudOnlyFiles { inCloud.insert(id) } else { inCloud.remove(id) }
        }
        return measured.mapValues(\.bytes)
    }

    /// The size column of a row.
    func sizeText(of item: FoundItem) -> String {
        guard let size = item.size else { return item.isOnDisk ? "…" : "" }
        if size == 0 && inCloud.contains(item.id) { return "в iCloud" }
        if partlyMeasured.contains(item.id) { return size > 0 ? "≥ " + Texts.size(size) : "?" }
        return size > 0 ? Texts.size(size) : "—"
    }

    // MARK: Result list

    private func rebuildSections() {
        let sections = board.sections(grouping: grouping, filter: filter)
        mainSections = sections.main
        doubtfulSections = sections.doubtful
        likelyCount = mainSections.reduce(0) { $0 + $1.rows.count }
        likelyTopLevelIDs = mainSections.flatMap { $0.rows.filter { $0.depth == 0 }.map(\.id) }
        rebuildDisplayRows()
    }

    private func rebuildDisplayRows() {
        var rows: [DisplayRow] = []
        for section in mainSections {
            rows.append(.header(SectionHeader(section)))
            if !collapsedSections.contains(section.id) { rows += section.rows.map(DisplayRow.item) }
        }
        let doubtfulCount = doubtfulSections.reduce(0) { $0 + $1.rows.count }
        if doubtfulCount > 0 {
            rows.append(.doubtfulDivider(count: doubtfulCount))
            if showsDoubtful {
                for section in doubtfulSections {
                    rows.append(.header(SectionHeader(section)))
                    if expandedDoubtfulSections.contains(section.id) { rows += section.rows.map(DisplayRow.item) }
                }
            }
        }
        if rows != displayRows { displayRows = rows }
    }

    var likelySize: Int64 { size(of: likelyTopLevelIDs) }

    /// Combined size of items, taken from the board so that it follows the sizes as they come in.
    func size(of ids: [String]) -> Int64 {
        ids.reduce(0) { $0 + (board.item($1)?.size ?? 0) }
    }

    func isCollapsed(_ header: SectionHeader) -> Bool {
        header.isDoubtful ? !expandedDoubtfulSections.contains(header.id) : collapsedSections.contains(header.id)
    }

    func toggleCollapsed(_ header: SectionHeader) {
        if header.isDoubtful {
            expandedDoubtfulSections.formSymmetricDifference([header.id])
        } else {
            collapsedSections.formSymmetricDifference([header.id])
        }
    }

    func toggle(_ id: String) {
        board.toggle(id)
    }

    func setChecked(_ ids: Set<String>, _ on: Bool) {
        board.setChecked(ids, on)
    }

    /// Checks a whole section, or unchecks it when everything in it is already checked.
    func toggle(_ header: SectionHeader) {
        board.setChecked(header.topLevelIDs, board.state(of: header.topLevelIDs) != .on)
    }

    /// Space bar: flips the check marks of the selected rows together.
    func toggleHighlighted() {
        let ids = highlighted.filter { board.item($0) != nil }
        guard !ids.isEmpty else { return }
        board.setChecked(ids, board.state(of: ids) != .on)
    }

    func items(_ ids: Set<String>) -> [FoundItem] {
        board.items.filter { ids.contains($0.id) }
    }

    func uncheckAll() {
        board.uncheckAll()
    }

    /// Leaves an item out of this search's results without touching it on disk.
    func hide(_ ids: Set<String>) {
        board.hide(ids: ids)
        highlighted.subtract(ids)
        rebuildSections()
    }

    // MARK: Removal

    func requestRemoval() {
        // While a search runs, the list is the previous search's and about to be replaced.
        let selection = board.selection
        guard phase == .results, !selection.isEmpty, removal == nil else { return }
        removal = RemovalSession(items: selection, mode: removalMode)
    }

    func performRemoval() {
        guard let session = removal, session.stage == .confirming, let query = result?.query else { return }
        session.stage = .running
        sizeTask?.cancel()
        // A fixture never gets a way to become root.
        let remover = Remover(environment: environment, elevator: isFixture ? nil : ElevationHelper.Elevator())
        Task {
            await session.measureMissingSizes()
            let report = await remover.remove(session.items, mode: session.mode) { progress in
                Task { @MainActor in session.progress = progress }
            }
            session.report = report
            let entry = HistoryEntry(id: session.id, query: query, report: report)
            history.insert(entry, at: 0)
            unsavedEntries.insert(entry.id)
            saveEntry(entry.id)
            session.stage = .finished

            // What went is not a result any more. The second look below takes a while, and the
            // list must not go on offering, checked, the things that were just removed.
            let gone = Set(report.succeeded.map(\.id))
            board.remove(ids: gone)
            highlighted.subtract(gone)
            rebuildSections()

            // Look again, the way one reruns `find` after `rm`, and show what is still there:
            // quickly, in the folders the removal touched, unless the user asks for a full search.
            verify(session, thorough: false)
        }
    }

    /// Searches again after a removal and reports what is still there. The search is `scanTask`,
    /// so a new search, Stop or closing the sheet ends it instead of leaving it to run unseen.
    func verify(_ session: RemovalSession, thorough: Bool) {
        guard let query = result?.query, session.stage == .finished else { return }
        scanTask?.cancel()
        sizeTask?.cancel()
        session.verification = .checking(thorough: thorough)
        scanGeneration += 1
        let generation = scanGeneration
        let previous = result
        let removed = session.items
        scanTask = Task {
            let fresh = if !thorough, let previous {
                await recheck(previous, removed: removed, generation: generation)
            } else {
                await scan(query, generation: generation)
            }
            guard generation == scanGeneration else { return }
            guard !Task.isCancelled, !fresh.wasCancelled else {
                session.verification = .stopped
                return
            }
            apply(fresh)
            phase = .results
            session.verification = .done(sure: fresh.items.filter { $0.relevance == .high }.count,
                                         toReview: fresh.items.filter { $0.relevance == .medium }.count,
                                         thorough: thorough)
        }
    }

    func closeRemoval() {
        if case .checking = removal?.verification {
            scanTask?.cancel()
            scanGeneration += 1
            // The list stays as it was before the search; what had no size yet still gets one.
            measureSizes()
        }
        removal = nil
    }

    // MARK: History and access

    /// Keep file locks and JSON work off the main thread, in the order requested by the window.
    private func accessStore<Value: Sendable>(_ operation: @escaping @Sendable (HistoryStore) -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            storeQueue.async { [store] in
                continuation.resume(returning: operation(store))
            }
        }
    }

    /// A slow initial read can finish after a removal. Keep any reports still waiting to be saved.
    private func mergeHistory(_ entries: [HistoryEntry]) {
        history = history.filter { unsavedEntries.contains($0.id) } + entries.filter { !unsavedEntries.contains($0.id) }
    }

    /// A retry uses the original report and never invokes the remover a second time.
    func saveEntry(_ id: UUID) {
        guard unsavedEntries.contains(id), let entry = history.first(where: { $0.id == id }),
              savingEntries.insert(id).inserted else { return }
        Task {
            defer { savingEntries.remove(id) }
            let saved = await accessStore { $0.append(entry) ? $0.entries() : nil }
            guard let saved else { return }
            unsavedEntries.remove(id)
            mergeHistory(saved)
        }
    }

    func clearHistory() async -> String? {
        let current = Set(history.map(\.id))
        guard await accessStore({ $0.clearEntries() }) else { return "Не удалось очистить журнал." }
        history.removeAll { current.contains($0.id) }
        unsavedEntries.subtract(current)
        return nil
    }

    /// Moves a trashed item back to where it was. Returns a message when that fails.
    func putBack(_ outcome: RemovalOutcome, in entry: HistoryEntry) async -> String? {
        guard !isRestoring, !savingEntries.contains(entry.id) else { return nil }
        isRestoring = true
        defer { isRestoring = false }
        var updated = entry
        updated.report.outcomes.removeAll { $0.id == outcome.id }
        let inMemory = unsavedEntries.contains(entry.id)
        let result: Result<Bool, TrashRestore.Refusal> = await accessStore { [environment, updated] store in
            do throws(TrashRestore.Refusal) {
                try TrashRestore.putBack(outcome, environment: environment)
                return .success(inMemory || store.replace(updated))
            } catch {
                return .failure(error)
            }
        }
        switch result {
        case .failure(let reason):
            return "Не удалось вернуть «\(outcome.name)». \(reason.text)"
        case .success(let saved):
            if let index = history.firstIndex(where: { $0.id == entry.id }) { history[index] = updated }
            return saved ? nil : "Объект «\(outcome.name)» возвращён. Не удалось обновить журнал."
        }
    }

    func refreshAccess() {
        let granted = isFixture || FullDiskAccess.isGranted
        // What may be read has changed: names read before must not stand in for that.
        if granted != hasFullDiskAccess { directoryCache.removeAll() }
        hasFullDiskAccess = granted
    }
}

/// Launch arguments, used for opening the app straight into a search and for testing.
/// `LaunchArguments` in the core parses them and lists them all; this adds what only the app needs.
///
///     --name <text>     a program or file name; may be repeated
///     --files           search for files by name instead of for a program
///     --vendor <text>   a company name; may be repeated
///     --scan            start searching at once
///     --fixture <path>  use an absolute root marked by make-fixture.sh and its real Users/tester directory
///     --show <what>     open "confirm", "history", "options" or "doubtful" once ready
///     --filter <text>   start with the result list filtered
///     --window <WxH>    open the window at this size, in points
///     --remove          with --fixture and --scan only, remove the initial scan's selection once
///     -removalMode permanent    start in permanent mode for this launch only
struct LaunchOptions {
    var target = SearchTarget.program
    var products: [String] = []
    var vendors: [String] = []
    var startScan = false
    var fixtureRoot: String?
    var show: String?
    var filter: String?
    var windowSize: CGSize?
    var removeAfterScan = false

    init(arguments: [String] = Array(CommandLine.arguments.dropFirst())) {
        let parsed = LaunchArguments(arguments: arguments)
        target = parsed.target
        products = parsed.products
        vendors = parsed.vendors
        startScan = parsed.startScan
        fixtureRoot = parsed.fixtureRoot
        show = parsed.show
        filter = parsed.filter
        windowSize = parsed.windowSize.map { CGSize(width: $0.width, height: $0.height) }
        removeAfterScan = parsed.removeAfterScan
    }

    /// Why the `--fixture` folder cannot be used, or nil when it can or none was given.
    ///
    /// A fixture run may remove things without asking. An empty variable in a script, a typo or
    /// "/" must therefore stop the launch, never quietly turn it into a run on the real disk.
    var fixtureProblem: String? {
        guard let root = fixtureRoot else { return nil }
        switch FixtureCheck.problem(at: root) {
        case .invalidRoot: return "--fixture needs an absolute path to an existing folder other than /"
        case .systemVolume: return "--fixture cannot use the system Data volume as its root"
        case .unknownHome: return "--fixture could not verify the current user's home directory"
        case .containsHome: return "--fixture cannot use the home directory or any of its parents"
        case .invalidMarker:
            return "\(root) needs a regular .uproot-fixture file owned by you (use Tools/make-fixture.sh)"
        case .invalidTester: return "\(root) needs real Users and Users/tester directories without symbolic links"
        case nil: return nil
        }
    }
}
