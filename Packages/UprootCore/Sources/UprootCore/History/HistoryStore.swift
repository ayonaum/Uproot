import Foundation

/// One finished removal, kept so the user can see later what was taken off the machine.
public struct HistoryEntry: Codable, Identifiable, Sendable {
    public var id: UUID
    public var query: SearchQuery
    public var report: RemovalReport

    public init(id: UUID = UUID(), query: SearchQuery, report: RemovalReport) {
        self.id = id
        self.query = query
        self.report = report
    }
}

/// Keeps the removal journal and the list of recent searches on disk.
public struct HistoryStore: Sendable {
    private let folder: URL
    private var journalURL: URL { folder.appendingPathComponent("history.json") }
    private var recentURL: URL { folder.appendingPathComponent("recent-searches.json") }

    public static let recentLimit = 12
    public static let journalLimit = 200
    private static let byteLimit = 256 * 1024 * 1024

    public init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Uproot", isDirectory: true)
    }

    /// Past removals, newest first.
    public func entries() -> [HistoryEntry] {
        withLock(for: journalURL) { try read(HistoryEntry.self, from: journalURL) } ?? []
    }

    /// Returns true only after the new journal has replaced the old one on disk.
    @discardableResult
    public func append(_ entry: HistoryEntry) -> Bool {
        update(HistoryEntry.self, at: journalURL) { all in
            all.insert(entry, at: 0)
            return Array(all.prefix(Self.journalLimit))
        }
    }

    /// A concurrent clear must not bring the entry back when a restore finishes.
    @discardableResult
    public func replace(_ entry: HistoryEntry) -> Bool {
        update(HistoryEntry.self, at: journalURL) { all in
            guard let index = all.firstIndex(where: { $0.id == entry.id }) else { return nil }
            all[index] = entry
            return all
        }
    }

    @discardableResult
    public func clearEntries() -> Bool {
        clear(journalURL)
    }

    /// Recent searches, newest first.
    public func recentQueries() -> [SearchQuery] {
        withLock(for: recentURL) { try read(SearchQuery.self, from: recentURL) } ?? []
    }

    @discardableResult
    public func noteSearch(_ query: SearchQuery) -> Bool {
        update(SearchQuery.self, at: recentURL) { all in
            all.removeAll { $0.products == query.products && $0.vendors == query.vendors }
            all.insert(query, at: 0)
            return Array(all.prefix(Self.recentLimit))
        }
    }

    @discardableResult
    public func clearRecentQueries() -> Bool {
        clear(recentURL)
    }

    // MARK: Disk access

    /// Atomic writes replace the file itself, so all copies of the app lock a stable sibling.
    /// Even a read can move a damaged file aside and must take the same lock.
    private func withLock<Value>(for url: URL, _ operation: () throws -> Value) -> Value? {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let lock = url.deletingPathExtension().appendingPathExtension("lock")
            let descriptor = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX) == 0 else { return nil }
            defer { flock(descriptor, LOCK_UN) }
            return try operation()
        } catch {
            return nil
        }
    }

    /// A failed read or edit leaves the previous list in place.
    private func update<Element: Codable>(_ type: Element.Type, at url: URL,
                                         edit: (inout [Element]) -> [Element]?) -> Bool {
        withLock(for: url) {
            var all = try read(type, from: url)
            guard let updated = edit(&all) else { return false }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(updated)
            guard data.count <= Self.byteLimit else { return false }
            try data.write(to: url, options: .atomic)
            return true
        } ?? false
    }

    private func clear(_ url: URL) -> Bool {
        withLock(for: url) { unlink(url.path) == 0 || errno == ENOENT } ?? false
    }

    /// Only a missing file is empty. A permissions error or a short read must stop a write.
    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> [T] {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return [] }
            throw CocoaError(.fileReadUnknown)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        if info.st_size > Self.byteLimit {
            try setAside(url)
            return []
        }
        let data = try file.read(upToCount: Int(info.st_size)) ?? Data()
        guard data.count == info.st_size, try file.read(upToCount: 1) == nil else {
            throw CocoaError(.fileReadUnknown)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let list = try? decoder.decode(LossyList<T>.self, from: data) { return list.elements }
        try setAside(url)
        return []
    }

    /// Preserve the original recovery name for the first file and never replace an older copy.
    private func setAside(_ url: URL) throws {
        let first = url.appendingPathExtension("unreadable")
        if renamex_np(url.path, first.path, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        let unique = url.appendingPathExtension("unreadable-" + UUID().uuidString)
        guard renamex_np(url.path, unique.path, UInt32(RENAME_EXCL)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// A list that leaves out the records it cannot decode, such as one written by a newer
    /// build with a status this one does not know, instead of failing as a whole.
    private struct LossyList<Element: Decodable>: Decodable {
        private struct Skipped: Decodable {}
        var elements: [Element] = []

        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            while !container.isAtEnd {
                if let element = try? container.decode(Element.self) {
                    elements.append(element)
                } else {
                    // A failed decode leaves the container where it was; step over the record.
                    _ = try container.decode(Skipped.self)
                }
            }
        }
    }
}

/// Puts back things this app moved to the Trash.
public enum TrashRestore {
    /// Why the recorded move cannot safely be reversed.
    public enum Refusal: Error, Sendable, Equatable {
        case outsideTrash
        case usedAdministrator
        case missingStamp
        case changedItem
        case protectedDestination
        case occupiedDestination
        case inaccessibleDestination
        case moveFailed
    }

    /// The two checked paths and the folders that would have to be recreated for this move.
    private struct Restore: Sendable {
        let location: String
        let stamp: TrashStamp
        let destination: String
        let ancestor: String
        let missing: [String]
    }

    /// Run the same checks as a restore without creating even an intermediate folder.
    public static func canPutBack(_ outcome: RemovalOutcome, environment: ScanEnvironment) -> Bool {
        (try? validate(outcome, environment: environment)) != nil
    }

    /// Check again at the time of the click. The journal and the disk can both change.
    public static func putBack(_ outcome: RemovalOutcome, environment: ScanEnvironment) throws(Refusal) {
        let restore = try validate(outcome, environment: environment)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let trash = open((restore.location as NSString).deletingLastPathComponent, flags)
        guard trash >= 0 else { throw .outsideTrash }
        defer { close(trash) }
        var parent = open(restore.ancestor, flags)
        guard parent >= 0 else { throw .inaccessibleDestination }
        defer { close(parent) }

        // Stay relative to checked directories. A link inserted while making a missing
        // parent must not redirect either the next mkdir or the move.
        for component in restore.missing.reversed() {
            guard mkdirat(parent, component, 0o755) == 0 || errno == EEXIST else {
                throw .inaccessibleDestination
            }
            let child = openat(parent, component, flags)
            guard child >= 0 else { throw .inaccessibleDestination }
            close(parent)
            parent = child
        }

        let source = (restore.location as NSString).lastPathComponent
        let destination = (restore.destination as NSString).lastPathComponent
        var info = stat()
        guard fstatat(trash, source, &info, AT_SYMLINK_NOFOLLOW) == 0,
              TrashStamp(info) == restore.stamp else { throw .changedItem }
        // A file that appeared after the check must never be overwritten.
        guard renameatx_np(trash, source, parent, destination, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? .occupiedDestination : .moveFailed
        }
    }

    /// The journal is editable by other programs. Neither path in it grants permission to move a file.
    private static func validate(_ outcome: RemovalOutcome, environment env: ScanEnvironment) throws(Refusal) -> Restore {
        guard case .trashed(let recorded?) = outcome.status, !recorded.utf8.contains(0),
              let location = PathText.normalized(recorded) else { throw .outsideTrash }
        guard !outcome.usedAdmin else { throw .usedAdministrator }
        guard let stamp = outcome.trashStamp else { throw .missingStamp }
        guard isInTrash(location, environment: env) else { throw .outsideTrash }
        guard TrashStamp(path: location) == stamp else { throw .changedItem }

        guard !outcome.path.utf8.contains(0), let destination = PathText.normalized(outcome.path) else {
            throw .protectedDestination
        }
        // The machine as written and as it really is: with a home folder that is a link, a journal
        // could name ~/Library/Preferences by its real path and pass a check made on the other.
        let key = PathText.key(destination)
        for machine in [env, env.resolvingLinks] {
            guard !PlacementResolver(environment: machine).isProtected(destination) else { throw .protectedDestination }
            for folder in ScanLayout.systemData(environment: machine) {
                guard let protected = PathText.normalizedKey(folder),
                      key != protected, !key.hasPrefix(protected + "/") else { throw .protectedDestination }
            }
        }

        var info = stat()
        guard lstat(destination, &info) != 0 else { throw .occupiedDestination }
        guard errno == ENOENT else { throw .inaccessibleDestination }
        var ancestor = (destination as NSString).deletingLastPathComponent
        var missing: [String] = []
        while lstat(ancestor, &info) != 0 {
            guard errno == ENOENT, ancestor != "/" else { throw .inaccessibleDestination }
            missing.append((ancestor as NSString).lastPathComponent)
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        guard info.st_mode & S_IFMT == S_IFDIR, isDirectPath(ancestor) else { throw .protectedDestination }
        return Restore(location: location, stamp: stamp, destination: destination, ancestor: ancestor, missing: missing)
    }

    /// Only immediate children of this user's own Trash can be restored.
    private static func isInTrash(_ location: String, environment env: ScanEnvironment) -> Bool {
        let parent = (location as NSString).deletingLastPathComponent
        let key = PathText.key(parent)
        // The remover reports where things really went, links resolved: a home folder that is a
        // link has its Trash at the real path.
        let homes = [env.home, env.resolvingLinks.home].compactMap { PathText.normalizedKey($0 + "/.Trash") }
        if homes.contains(key) { return isDirectPath(parent) }
        // A fixture on the startup disk must never use the real volume's Trash.
        if !env.systemRoot.isEmpty {
            guard let root = PathText.normalizedKey(env.systemRoot), key.hasPrefix(root + "/") else { return false }
        }
        guard key.hasSuffix("/.trashes/\(env.uid)"), isDirectPath(parent) else { return false }
        // A trashed link belongs to its parent's volume, even if its target is on another disk.
        var info = stat()
        guard lstat(location, &info) == 0 else { return false }
        let volumePath = info.st_mode & S_IFMT == S_IFLNK ? parent : location
        var volume = statfs()
        guard statfs(volumePath, &volume) == 0 else { return false }
        let mount = withUnsafeBytes(of: &volume.f_mntonname) { bytes in
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
        }
        guard let mount else { return false }
        return key == PathText.normalizedKey(mount + "/.Trashes/\(env.uid)")
    }

    /// A link in a parent could redirect a journal path to an unrelated folder.
    private static func isDirectPath(_ path: String) -> Bool {
        guard let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        return PathText.key(String(cString: resolved)) == PathText.key(path)
    }
}
