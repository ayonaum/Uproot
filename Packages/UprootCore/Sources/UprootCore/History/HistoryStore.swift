import Foundation
import os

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

/// Keeps each removal in its own file under history/ and recent searches in a separate list.
/// All builds share history.lock, including those that still write the single history.json list.
public struct HistoryStore: Sendable {
    private let folder: URL
    private var journalURL: URL { folder.appendingPathComponent("history.json") }
    private var directoryURL: URL { folder.appendingPathComponent("history", isDirectory: true) }
    private var recentURL: URL { folder.appendingPathComponent("recent-searches.json") }

    public static let recentLimit = 12
    public static let journalLimit = 200
    private static let byteLimit = 256 * 1024 * 1024
    private static let entryByteLimit = 64 * 1024 * 1024

    public init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Uproot", isDirectory: true)
    }

    /// Returns readable removals newest first. Unreadable records stay in place for a later build.
    public func entries() -> [HistoryEntry] {
        withJournal { directory, files in
            files.sorted { $0.name > $1.name }.compactMap { readEntry($0, in: directory) }
        } ?? []
    }

    /// Writes one removal and checks only the oldest files for eviction. A retry after
    /// an interrupted cleanup must not duplicate a record or overwrite a later restore.
    @discardableResult
    public func append(_ entry: HistoryEntry) -> Bool {
        withJournal { directory, files in
            var files = files
            if let existing = files.first(where: { $0.id == entry.id }) {
                guard readEntry(existing, in: directory) != nil else { return false }
            } else {
                let file = EntryFile(entry)
                try write(entry, to: file, in: directory)
                files.append(file)
            }
            if files.count > Self.journalLimit {
                files.sort { $0.name > $1.name }
                for old in files.dropFirst(Self.journalLimit) {
                    // A future status or an oversized report may be readable in another build.
                    guard readEntry(old, in: directory) != nil else { continue }
                    try removeFile(old.name, in: directory)
                }
            }
            return true
        } ?? false
    }

    /// Updates only the readable record with this ID. A restore that finishes after
    /// another copy cleared the journal must not bring the entry back.
    @discardableResult
    public func replace(_ entry: HistoryEntry) -> Bool {
        withJournal { directory, files in
            guard let file = files.first(where: { $0.id == entry.id }),
                  readEntry(file, in: directory) != nil else { return false }
            try write(entry, to: file, in: directory, mode: .replace)
            return true
        } ?? false
    }

    /// An explicit clear also removes the original lists kept after successful migrations.
    @discardableResult
    public func clearEntries() -> Bool {
        withJournal { directory, files in
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            for file in files { try removeFile(file.name, in: directory) }
            let archived = journalURL.lastPathComponent + ".migrated"
            for name in names {
                guard name == archived || (name.hasPrefix(archived + "-") &&
                    UUID(uuidString: String(name.dropFirst(archived.count + 1))) != nil) else { continue }
                try removeFile(folder.appendingPathComponent(name).path, in: AT_FDCWD)
            }
            return true
        } ?? false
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

    // MARK: Removal journal

    /// The UTC time sorts reports by second. Within a second use the original list
    /// order for migrated records or the fractional seconds lost when encoding new ones.
    private struct EntryFile {
        let name: String
        let id: UUID

        init(_ entry: HistoryEntry, legacyOrder: Int? = nil) {
            id = entry.id
            let date = entry.report.date
            let stamp = date.ISO8601Format(.iso8601.dateSeparator(.omitted).timeSeparator(.omitted))
            let order = legacyOrder ?? Calendar(identifier: .iso8601).component(.nanosecond, from: date)
            name = "\(stamp)-\(String(format: "%09d", order))-\(id.uuidString).json"
        }

        /// Only files named by the journal are eligible for cleanup. Check the fixed
        /// UTC prefix without parsing two hundred dates on each write.
        init?(name: String) {
            let prefix = "00000000T000000Z-000000000-".utf8
            let suffix = ".json"
            guard name.utf8.count == prefix.count + 36 + suffix.utf8.count, name.hasSuffix(suffix) else { return nil }
            for (byte, expected) in zip(name.utf8, prefix) {
                if expected == UInt8(ascii: "0") {
                    guard (48...57).contains(byte) else { return nil }
                } else if byte != expected {
                    return nil
                }
            }
            guard let id = UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))) else {
                return nil
            }
            self.name = name
            self.id = id
        }
    }

    /// Pin the journal directory for reads, writes and removals. A link in its place
    /// must never direct a clear or an eviction into another folder.
    private func withJournal<Value>(_ operation: (Int32, [EntryFile]) throws -> Value) -> Value? {
        withLock(for: journalURL) {
            guard mkdir(directoryURL.path, 0o700) == 0 || errno == EEXIST else {
                throw CocoaError(.fileWriteUnknown)
            }
            let directory = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw CocoaError(.fileReadUnknown) }
            guard let handle = fdopendir(directory) else {
                close(directory)
                throw CocoaError(.fileReadUnknown)
            }
            defer { closedir(handle) }
            var files = try entryFiles(in: handle)
            try migrateJournal(into: dirfd(handle), files: &files)
            return try operation(dirfd(handle), files)
        }
    }

    /// A partial directory listing must not authorize an insert or a migration.
    private func entryFiles(in handle: UnsafeMutablePointer<DIR>) throws -> [EntryFile] {
        var files: [EntryFile] = []
        while true {
            errno = 0
            guard let item = readdir(handle) else {
                guard errno == 0 else { throw CocoaError(.fileReadUnknown) }
                return files
            }
            let length = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: &item.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            if let name, let file = EntryFile(name: name) { files.append(file) }
        }
    }

    /// Check on every access because an older build can create history.json again.
    /// A failed import keeps the source in place and the next attempt skips completed IDs.
    private func migrateJournal(into directory: Int32, files: inout [EntryFile]) throws {
        guard let entries = try readList(HistoryEntry.self, from: journalURL) else { return }
        var known = Set(files.map(\.id))
        for (index, entry) in entries.enumerated() where known.insert(entry.id).inserted {
            let file = EntryFile(entry, legacyOrder: entries.count - index)
            try write(entry, to: file, in: directory, mode: .migrate)
            files.append(file)
        }
        try setAside(journalURL, as: "migrated")
    }

    /// The name and the report must agree before the file can be displayed, replaced or pruned.
    private func readEntry(_ file: EntryFile, in directory: Int32) -> HistoryEntry? {
        let descriptor = openat(directory, file.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0, let data = try? readData(descriptor, limit: Self.entryByteLimit) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let entry = try? decoder.decode(HistoryEntry.self, from: data), entry.id == file.id else { return nil }
        return entry
    }

    /// An old list can contain a report larger than the new read limit. Preserve it as
    /// a separate file so it cannot block migration of every other record.
    private enum WriteMode {
        case append, replace, migrate
    }

    /// Stage the atomic write beside the lock so the final rename can use the open directory.
    /// An insert requires a free name and a swap requires an existing record.
    private func write(_ entry: HistoryEntry, to file: EntryFile, in directory: Int32,
                       mode: WriteMode = .append) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entry)
        guard mode == .migrate || data.count <= Self.entryByteLimit else { throw CocoaError(.fileWriteUnknown) }
        let temporary = folder.appendingPathComponent(".history-" + UUID().uuidString)
        try data.write(to: temporary, options: .atomic)
        let flags = UInt32(mode == .replace ? RENAME_SWAP : RENAME_EXCL)
        guard renameatx_np(AT_FDCWD, temporary.path, directory, file.name, flags) == 0 else {
            unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown)
        }
        if mode == .replace { try removeFile(temporary.path, in: AT_FDCWD) }
    }

    /// A link or special file with a journal name is never a removal record.
    private func removeFile(_ name: String, in directory: Int32) throws {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, unlinkat(directory, name, 0) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: Disk access

    /// Atomic writes replace the file itself, so all copies of the app lock a stable sibling.
    /// Even a read can move a damaged file aside and must take the same lock.
    private func withLock<Value>(for url: URL, _ operation: () throws -> Value) -> Value? {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let lock = url.deletingPathExtension().appendingPathExtension("lock")
            let descriptor = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else {
                Self.logger.error("Could not open the lock for \(url.lastPathComponent, privacy: .public): errno \(errno)")
                return nil
            }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX) == 0 else {
                Self.logger.error("Could not lock \(url.lastPathComponent, privacy: .public): errno \(errno)")
                return nil
            }
            defer { flock(descriptor, LOCK_UN) }
            return try operation()
        } catch {
            // The window says the write failed; this says why, for whoever reads the system log.
            Self.logger.error("Reading or writing \(url.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static let logger = Logger(subsystem: "app.uproot.Uproot", category: "history")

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

    /// Recent searches treat a missing or safely set aside list as empty.
    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> [T] {
        try readList(type, from: url) ?? []
    }

    /// Only a missing or safely set aside list is absent. An empty list still needs archiving.
    private func readList<T: Decodable>(_ type: T.Type, from url: URL) throws -> [T]? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw CocoaError(.fileReadUnknown)
        }
        if let data = try readData(descriptor, limit: Self.byteLimit) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let list = try? decoder.decode(LossyList<T>.self, from: data) { return list.elements }
        }
        try setAside(url, as: "unreadable")
        return nil
    }

    /// Takes ownership of the descriptor. Only an oversized file returns nil. A permissions
    /// error, a special file or a short read must stop the write.
    private func readData(_ descriptor: Int32, limit: Int) throws -> Data? {
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        guard info.st_size <= limit else { return nil }
        let data = try file.read(upToCount: Int(info.st_size)) ?? Data()
        guard data.count == info.st_size, try file.read(upToCount: 1) == nil else {
            throw CocoaError(.fileReadUnknown)
        }
        return data
    }

    /// Preserve the original recovery name for the first file and never replace an older copy.
    private func setAside(_ url: URL, as suffix: String) throws {
        let first = url.appendingPathExtension(suffix)
        if renamex_np(url.path, first.path, UInt32(RENAME_EXCL)) == 0 { return }
        guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        let unique = url.appendingPathExtension(suffix + "-" + UUID().uuidString)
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
