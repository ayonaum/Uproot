import Foundation

/// Turns raw hits into the final list of items: judges each one, nests items found
/// inside vendor folders, and decides whether such a folder can go as a whole.
struct Assembler {
    private let env: ScanEnvironment
    private let resolver: PlacementResolver
    private let terms: TermSet
    /// In a file search matched folders do not swallow the matches inside them, and no folder is promoted.
    private let fileSearch: Bool
    /// Lowercased identifiers of the Apple apps found that can be uninstalled; see `BundleInspector`.
    private let removableApple: [String]
    private let bundleInfo: BundleInfoCache
    private var items: [Substring: FoundItem] = [:]
    /// Paths of items whose own name matched the product; whatever lies inside them is implied.
    private var owningPaths = Set<Substring>()
    /// Folders that hold found items without being one themselves: vendor folders, package folders.
    private var containerPaths = Set<Substring>()
    /// Items that are never promoted for what they hold: the user's own and macOS's own.
    private var unpromotablePaths = Set<Substring>()

    init(environment: ScanEnvironment, resolver: PlacementResolver, terms: TermSet, fileSearch: Bool = false,
         removableAppleIdentifiers: [String] = [], bundleInfo: BundleInfoCache = BundleInfoCache()) {
        self.env = environment
        self.resolver = resolver
        self.terms = terms
        self.fileSearch = fileSearch
        self.removableApple = removableAppleIdentifiers.map { $0.lowercased() }
        self.bundleInfo = bundleInfo
    }

    func contains(path: String) -> Bool { items[path[...]] != nil }

    /// The found item that `path` is, or lies inside, when the scan is sure about that item.
    func trustedItem(containing path: String) -> FoundItem? {
        var current = path[...]
        while !current.isEmpty && current != "/" {
            if let item = items[current], item.isOnDisk, item.relevance == .high { return item }
            current = Self.parent(of: current)
        }
        return nil
    }

    /// Returns false when nothing was found at `path`.
    mutating func setDetail(_ detail: ItemDetail, forPath path: String) -> Bool {
        guard contains(path: path) else { return false }
        items[path[...]]?.detail = detail
        return true
    }

    mutating func add(items newItems: [FoundItem]) {
        for item in newItems { add(item: item) }
    }

    mutating func add(item: FoundItem) {
        items[item.id[...]] = item
    }

    mutating func add(hits: [String: RawHit]) {
        // Shallow paths first, so an owning folder is known before what lies inside it.
        for hit in hits.values.sorted(by: { $0.path.utf8.count < $1.path.utf8.count }) {
            add(hit: hit)
        }
    }

    mutating func add(hit: RawHit) {
        let path = hit.path[...]
        guard !isInsideOwningItem(path) else { return }
        var info = stat()
        guard lstat(hit.path, &info) == 0 else { return }

        let placement = resolver.resolve(path: hit.path)
        let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
        let kind: ItemKind = hit.isBundle ? .bundle : isDirectory ? .folder
            : (info.st_mode & S_IFMT) == S_IFLNK ? .symlink : .file

        var detail = hit.detail
        var extraReasons = hit.extraReasons
        var corroborated = extraReasons.contains { if case .installedByPackage = $0 { true } else { false } }
        if detail == .none, hit.isBundle, let ext = Bundles.pathExtension(of: hit.path), Bundles.identifiable.contains(ext),
           let bundle = BundleInspector.info(atPath: hit.path, cache: bundleInfo) {
            detail = .bundle(identifier: bundle.identifier, version: bundle.version)
            // "zoom.us.app" is Zoom when its identifier is "us.zoom.xos"; "Terrain FX.app" with
            // "com.vendor.terrainfx" is not what a search for "Terrain" asked for.
            if let identifier = bundle.identifier, hit.evaluation.product?.term.role == .product,
               let match = terms.evaluate(NameFolding.fold(identifier)).product, match.kind >= .identifier {
                corroborated = true
                extraReasons.append(.bundleIdentifier(id: identifier))
            }
        }

        let verdict = RelevanceScorer.score(.init(product: hit.evaluation.product, vendor: hit.evaluation.vendor,
                                                  underVendor: hit.underVendor, foreignBundle: hit.foreignBundle,
                                                  corroborated: corroborated && hit.hasProductMatch,
                                                  fileSearch: fileSearch, placement: placement))
        var relevance = hit.forcedRelevance ?? verdict.relevance
        var reasons = verdict.reasons + extraReasons

        let name: String
        if let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")), path.utf8.last != UInt8(ascii: "/") {
            name = String(path[path.utf8.index(after: slash)...])
        } else {
            name = (hit.path as NSString).lastPathComponent
        }
        // Apps built into macOS cannot be uninstalled, and what they keep is the user's own:
        // a search for "Notes" must not come back with the notes ticked for removal.
        let isMacOS = belongsToMacOS(name: name, info: info)
        if relevance == .high, isMacOS {
            relevance = .medium
            reasons.append(.partOfMacOS)
        }
        if isMacOS || placement.personal { unpromotablePaths.insert(path) }
        items[path] = FoundItem(
            id: hit.path, kind: kind, path: hit.path, name: name, category: placement.category,
            relevance: relevance, reasons: reasons,
            locationTitle: placement.locationTitle, owner: placement.owner,
            needsAdmin: Self.needsAdmin(path: hit.path, info: info, uid: env.uid),
            detail: detail,
            modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)))

        if hit.hasProductMatch && !(fileSearch && isDirectory && !hit.isBundle) {
            owningPaths.insert(path)
        } else if isDirectory && !hit.isBundle && !fileSearch && hit.forcedRelevance == nil {
            // A folder a package owns outright is not a vendor folder: nothing in it is "unrelated".
            containerPaths.insert(path)
        }
    }

    /// Whether an item is macOS's own rather than what a program left behind: the system forbids
    /// removing it, or it carries the name of an Apple app other than the removable ones found.
    private func belongsToMacOS(name: String, info: stat) -> Bool {
        if Self.isGuardedBySystem(info) { return true }
        let lowered = name.lowercased()
        // ".GlobalPreferences.plist" holds the settings shared by every app.
        guard Self.carriesAppleIdentifier(lowered) || lowered.hasPrefix(".globalpreferences") else { return false }
        // Whole parts of the name only: Xcode's "com.apple.dt.xcode" is not "com.apple.dt.xcodeserver".
        return !removableApple.contains { BundleInspector.name(lowered, carries: $0) }
    }

    /// True for names such as "com.apple.Notes.plist" and "group.com.apple.notes".
    static func carriesAppleIdentifier(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.hasPrefix("com.apple.") || lowered.contains(".com.apple.")
    }

    /// macOS marks what must stay: "restricted" for what system integrity protection covers,
    /// "sunlnk" for folders such as /Library/Preferences/SystemConfiguration. Not even root may
    /// remove these, and trying would still empty a folder before failing on the folder itself.
    /// "schg" and "sappnd" are locks only root can set: an administrator meant the item to stay,
    /// and a removal would have to lift the lock first.
    static func isGuardedBySystem(_ info: stat) -> Bool {
        info.st_flags & UInt32(SF_RESTRICTED | SF_NOUNLINK | SF_IMMUTABLE | SF_APPEND) != 0
    }

    mutating func finish() -> [FoundItem] {
        // An item added before its owning ancestor was known is implied by that ancestor.
        for path in Array(items.keys) where items[path]?.isOnDisk == true && isInsideOwningItem(path) {
            items[path] = nil
            containerPaths.remove(path)
        }

        var ancestors = Set<Substring>()
        var trustedAncestors = Set<Substring>()
        for id in Array(items.keys) {
            guard let item = items[id], item.isOnDisk else { continue }
            let path = item.path[...]
            let parent = nearestItem(above: path)
            items[id]?.parentID = parent
            if !containerPaths.isEmpty {
                Self.recordAncestors(of: path, in: &ancestors)
                // A promoted container already has a high descendant, so it adds no new ancestors.
                if item.relevance == .high { Self.recordAncestors(of: path, in: &trustedAncestors) }
            }
        }

        // Deepest containers first: an inner folder may complete the outer one.
        for path in containerPaths.sorted(by: { $0.utf8.count > $1.utf8.count }) {
            guard var item = items[path] else { continue }
            let foundInside = trustedAncestors.contains(path)
            let coverage = coverage(of: item.path, ancestors: ancestors)
            // What a folder holds does not make the user's own folder, or one of macOS's, a leftover.
            let promotable = !unpromotablePaths.contains(path) && !item.reasons.contains(.partOfMacOS)
            if foundInside && coverage.complete && promotable {
                if item.relevance != .high {
                    item.relevance = .high
                    item.reasons.append(.holdsOnlyFoundItems)
                }
            } else {
                item.unrelatedChildCount = coverage.unrelated
            }
            items[path] = item
        }

        return Self.sorted(Array(items.values))
    }

    // MARK: Ordering

    /// Sort small keys and move each full item only once.
    static func sorted(_ items: [FoundItem]) -> [FoundItem] {
        guard items.count > 1 else { return items }
        let width = SortKey.numberWidth(in: items)
        var keys = items.indices.map { SortKey(item: items[$0], index: $0, width: width) }
        keys.sort { left, right in
            if left.category != right.category { return left.category < right.category }
            if left.relevance != right.relevance { return left.relevance > right.relevance }
            let order = left.path.withUnsafeBytes { first in
                right.path.withUnsafeBytes { second in
                    guard let start = first.baseAddress, let other = second.baseAddress else { return Int32(0) }
                    return memcmp(start, other, min(first.count, second.count))
                }
            }
            if order != 0 { return order < 0 }
            if left.path.count != right.path.count { return left.path.count < right.path.count }
            // Put "2" before "02", and lowercase before uppercase for otherwise equal ASCII names.
            let first = items[left.index].path.utf8
            let second = items[right.index].path.utf8
            if first.count != second.count { return first.count < second.count }
            return second.lexicographicallyPrecedes(first)
        }
        return keys.map { items[$0.index] }
    }

    /// Decimal runs have a common width, so a byte comparison also orders numbers too large for Int.
    private struct SortKey {
        let category: Int
        let relevance: Relevance
        let path: [UInt8]
        let index: Int

        static func numberWidth(in items: [FoundItem]) -> Int {
            var width = 0
            for item in items {
                var path = item.path
                path.withUTF8 { bytes in
                    var length = 0
                    for byte in bytes {
                        length = (48...57).contains(byte) ? length + 1 : 0
                        width = max(width, length)
                    }
                }
            }
            return width
        }

        init(item: FoundItem, index: Int, width: Int) {
            self.category = item.category.order
            self.relevance = item.relevance
            self.index = index
            var lowered = item.path.lowercased()
            self.path = lowered.withUTF8 { bytes in
                var key = [UInt8]()
                key.reserveCapacity(bytes.count + width)
                var start = 0
                while start < bytes.count {
                    if (48...57).contains(bytes[start]) {
                        var end = start + 1
                        while end < bytes.count && (48...57).contains(bytes[end]) { end += 1 }
                        for _ in (end - start)..<width { key.append(48) }
                        while start < end {
                            key.append(bytes[start])
                            start += 1
                        }
                    } else {
                        key.append(bytes[start])
                        start += 1
                    }
                }
                return key
            }
        }
    }

    // MARK: Structure

    /// Stop at the root and keep each prefix in the original path's storage.
    private static func parent(of path: Substring) -> Substring {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "" }
        return path[..<slash]
    }

    /// Siblings share all prefixes above the first one already recorded.
    private static func recordAncestors(of path: Substring, in ancestors: inout Set<Substring>) {
        var current = parent(of: path)
        while !current.isEmpty && ancestors.insert(current).inserted {
            current = parent(of: current)
        }
    }

    private func isInsideOwningItem(_ path: Substring) -> Bool {
        guard !owningPaths.isEmpty else { return false }
        var current = Self.parent(of: path)
        while !current.isEmpty {
            if owningPaths.contains(current) { return true }
            current = Self.parent(of: current)
        }
        return false
    }

    private func nearestItem(above path: Substring) -> String? {
        var current = Self.parent(of: path)
        while !current.isEmpty {
            if let item = items[current], item.isOnDisk { return item.id }
            current = Self.parent(of: current)
        }
        return nil
    }

    /// Whether everything in a folder is a found item the scan is sure of, and how many
    /// things directly inside are not part of the results at all.
    private func coverage(of folder: String, ancestors: Set<Substring>) -> (complete: Bool, unrelated: Int) {
        guard let entries = Self.entries(of: folder) else { return (false, 0) }
        var unrelated = 0
        var complete = true
        for entry in entries {
            let path = folder + "/" + entry
            if let item = items[path[...]] {
                if item.relevance != .high { complete = false }
            } else if !Bundles.isBundle(name: entry), isFullyCovered(path, depth: 1) {
                continue
            } else {
                complete = false
                if !ancestors.contains(path[...]) { unrelated += 1 }
            }
        }
        return (complete, unrelated)
    }

    private func isFullyCovered(_ folder: String, depth: Int) -> Bool {
        guard depth <= 6, let entries = Self.entries(of: folder), entries.count <= 500 else { return false }
        for entry in entries {
            let path = folder + "/" + entry
            if let item = items[path[...]] {
                if item.relevance != .high { return false }
            } else if Bundles.isBundle(name: entry) || !isFullyCovered(path, depth: depth + 1) {
                return false
            }
        }
        return true
    }

    /// What a folder holds, or nil when it cannot be read. A folder that cannot be read is not
    /// an empty one: what is in it is unknown, so nothing above it may be called fully covered.
    private static func entries(of folder: String) -> [String]? {
        // Check for a plain directory as we open it. A link to an empty folder is still an unrelated item.
        let descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        guard let directory = fdopendir(descriptor) else {
            close(descriptor)
            return nil
        }
        defer { closedir(directory) }
        var entries = [String]()
        while true {
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? entries : nil }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { tuple in
                tuple.withMemoryRebound(to: UInt8.self, capacity: length) { bytes in
                    HitCollector.decodeName(UnsafeBufferPointer(start: bytes, count: length))
                }
            }
            guard let name else { return nil }
            if name != "." && name != ".." && !Receipts.ignorable.contains(name) { entries.append(name) }
        }
    }

    /// Whether removing the item takes more rights than the current user has.
    static func needsAdmin(path: String, info: stat, uid: uid_t) -> Bool {
        let prefix = Self.parent(of: path[...])
        let parent = prefix.isEmpty || path.utf8.last == UInt8(ascii: "/")
            ? (path as NSString).deletingLastPathComponent : String(prefix)
        if access(parent, W_OK) != 0 { return true }
        var parentInfo = stat()
        if stat(parent, &parentInfo) == 0, parentInfo.st_mode & S_ISVTX != 0,
           info.st_uid != uid, parentInfo.st_uid != uid {
            return true
        }
        // Moving or emptying a folder needs write access to the folder itself.
        if (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid != uid, access(path, W_OK) != 0 { return true }
        return false
    }
}
