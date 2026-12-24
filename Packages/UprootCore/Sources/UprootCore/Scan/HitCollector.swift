import Foundation
import os

/// A name on disk that matched the search, before it is judged and turned into an item.
struct RawHit: Sendable {
    var path: String
    var type: EntryType
    var isBundle: Bool
    var evaluation: NameEvaluation
    var underVendor = false
    var foreignBundle: String?
    /// Reasons that do not come from the name, such as "installed by package".
    var extraReasons: [MatchReason] = []
    /// Set for hits found through something other than their name.
    var forcedRelevance: Relevance?
    var detail: ItemDetail = .none

    var hasProductMatch: Bool { evaluation.product != nil }
}

/// Receives every directory entry of the walk, keeps the ones that match and
/// tells the walker which directories to open.
final class HitCollector: @unchecked Sendable {
    private struct State {
        var hits: [String: RawHit] = [:]
        var recentNames: [String] = []
        var unreadable: [String] = []
        var unreadableCount = 0
        /// Every folder counted, so that one the walk and the identifier lookup both failed to read counts once.
        var unreadablePaths = Set<String>()
    }

    private let terms: TermSet
    private let layout: ScanLayout
    /// Fast names are already NFC, so compare them with the same spelling of each skipped name.
    private let skippedNamesByLength: [Int: [[UInt8]]]
    /// Only these last components can require a lookup of the entire path.
    private let restrictedNames: Set<String>
    private let placement: PlacementResolver
    private let options: ScanOptions
    private let excludes: [String]
    /// A file search lists matches inside matching folders too, as `find` would.
    private let listsInsideMatches: Bool
    private let hitLimit: Int?
    private let onLimitReached: (@Sendable () -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let logger = Logger(subsystem: "app.uproot.Uproot", category: "scan")

    /// The first `hitLimit` distinct paths depend on which walker threads get here first.
    /// The callback runs once outside the lock, immediately for a nonpositive limit.
    init(terms: TermSet, layout: ScanLayout, placement: PlacementResolver, options: ScanOptions, excludes: [String],
         listsInsideMatches: Bool = false, hitLimit: Int? = nil, onLimitReached: (@Sendable () -> Void)? = nil) {
        self.terms = terms
        self.layout = layout
        let names = layout.skippedNames.map { Array($0.precomposedStringWithCanonicalMapping.utf8) }
        self.skippedNamesByLength = Dictionary(grouping: names, by: \.count)
        let restricted = layout.skippedPaths.union(layout.shallowPaths)
        self.restrictedNames = Set(restricted.map { ($0 as NSString).lastPathComponent })
        self.placement = placement
        self.options = options
        self.listsInsideMatches = listsInsideMatches
        self.excludes = excludes.map { $0.lowercased() }.filter { !$0.isEmpty }
        self.hitLimit = hitLimit
        self.onLimitReached = onLimitReached
        if let hitLimit, hitLimit <= 0 { onLimitReached?() }
    }

    var hits: [String: RawHit] { state.withLock { $0.hits } }
    var hitCount: Int { state.withLock { $0.hits.count } }
    var limitReached: Bool {
        guard let hitLimit else { return false }
        return state.withLock { $0.hits.count >= hitLimit }
    }
    var recentNames: [String] { state.withLock { $0.recentNames } }
    var unreadable: (sample: [String], count: Int) { state.withLock { ($0.unreadable, $0.unreadableCount) } }

    func noteUnreadable(path: String, code: Int32) {
        guard code == EACCES || code == EPERM || code == ESTALE || code == ELOOP || code == ENOTDIR else { return }
        state.withLock {
            guard $0.unreadablePaths.insert(path).inserted else { return }
            $0.unreadableCount += 1
            if $0.unreadable.count < 200 { $0.unreadable.append(path) }
        }
    }

    func isExcluded(_ path: String) -> Bool {
        guard !excludes.isEmpty else { return false }
        let lowered = path.lowercased()
        return excludes.contains { lowered.contains($0) }
    }

    /// Replacing a bad byte with U+FFFD could point the scan at a different file.
    static func decodeName(_ bytes: UnsafeBufferPointer<UInt8>) -> String? {
        String(bytes: bytes, encoding: .utf8)
    }

    /// The walker's callback. Runs on many threads at once.
    func visit(parent: WalkDirectory, name bytes: UnsafeBufferPointer<UInt8>, type: EntryType,
               scratch: inout [UInt8]) -> WalkDirectory? {
        if type == .directory, let candidates = skippedNamesByLength[bytes.count],
           candidates.contains(where: { bytes.elementsEqual($0) }) { return nil }

        // Most names cannot match; settle those without building a String.
        let squashed = NameFolding.squashASCII(bytes, into: &scratch) || NameFolding.squashUTF8(bytes, into: &scratch)
        if squashed && !terms.mayMatch(scratch) {
            guard type == .directory, parent.remainingDepth > 0 else { return nil }
            // Both fast paths verify every byte of the directory name.
            return descend(parent: parent, name: String(decoding: bytes, as: UTF8.self))
        }

        guard let name = Self.decodeName(bytes) else {
            logger.error("Skipping a name with invalid UTF-8 in \(parent.path, privacy: .private)")
            return nil
        }
        if name == ".DS_Store" || name == ".localized" { return nil }
        // A decomposed name can still equal a skipped name even when its bytes differ.
        if type == .directory, !squashed, layout.skippedNames.contains(name) { return nil }
        let evaluation = terms.evaluate(NameFolding.fold(name))
        if evaluation.isEmpty {
            return type == .directory ? descend(parent: parent, name: name) : nil
        }

        let path = Self.join(parent.path, name)
        if isExcluded(path) { return nil }
        // A place the scan stays out of is not a result either.
        if type == .directory, layout.skippedPaths.contains(path) { return nil }
        // A standard folder is nobody's leftover: "Preferences" or "VST3" as a search word must
        // not offer the folder of that name, nor a link standing in its place. A program search
        // looks inside it instead; a file search lists it, as `find` would, and the remover refuses it.
        if !listsInsideMatches, placement.isProtected(path) {
            return type == .directory ? descend(parent: parent, name: name) : nil
        }

        let isBundle = type == .directory && Bundles.isBundle(name: name)
        // Inside a vendor folder the vendor's name on every file adds nothing; the folder stands for them.
        if evaluation.product == nil && parent.underVendor {
            return type == .directory && !isBundle ? descend(parent: parent, name: name) : nil
        }
        let hit = RawHit(path: path, type: type, isBundle: isBundle, evaluation: evaluation,
                         underVendor: parent.underVendor, foreignBundle: parent.foreignBundle)
        let reachedLimit = state.withLock {
            if let hitLimit, $0.hits.count >= hitLimit { return false }
            $0.hits[path] = hit
            $0.recentNames.append(name)
            if $0.recentNames.count > 6 { $0.recentNames.removeFirst() }
            return $0.hits.count == hitLimit
        }
        if reachedLimit { onLimitReached?() }

        // A product match stands for everything inside it. A vendor folder is opened to
        // find the product within, since the vendor may have other products installed.
        guard evaluation.product == nil || listsInsideMatches, type == .directory, !isBundle else { return nil }
        guard var child = descend(parent: parent, name: name) else { return nil }
        if let vendor = evaluation.vendor, vendor.kind.isStrong || vendor.term.isDistinctive {
            child.underVendor = true
        }
        return child
    }

    private func descend(parent: WalkDirectory, name: String) -> WalkDirectory? {
        guard parent.remainingDepth > 0 else { return nil }
        let path = Self.join(parent.path, name)
        let checkPath = restrictedNames.contains(name)
        if checkPath && layout.skippedPaths.contains(path) { return nil }

        let depthLeft = parent.remainingDepth == Int.max ? Int.max : parent.remainingDepth - 1
        var child = WalkDirectory(path: path, remainingDepth: depthLeft,
                                  underVendor: parent.underVendor, foreignBundle: parent.foreignBundle)
        if checkPath && layout.shallowPaths.contains(path) { child.remainingDepth = 0 }
        if Bundles.isBundle(name: name) {
            guard options.searchInsideBundles else { return nil }
            if child.foreignBundle == nil { child.foreignBundle = name }
        }
        return child
    }

    static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }
}
