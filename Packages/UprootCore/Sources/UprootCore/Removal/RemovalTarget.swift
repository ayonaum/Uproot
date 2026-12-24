import Foundation
import os

/// An item to remove, pinned down at the moment of removal: the real folder it is in, with every
/// link on the way resolved, and its own name in that folder.
///
/// The list says where an item was during the scan, written however its source wrote it. What
/// gets removed is decided here instead, from the disk as it is now, so that a link put in place
/// of a folder on the way cannot lead the removal somewhere else, such as into ~/Library.
struct RemovalTarget: Sendable, Equatable {
    /// The folder the item is in, as `realpath` gives it: no links, the case as on disk.
    var parent: String
    /// The item's own name; a link here is the link itself, never what it points to.
    var name: String

    var path: String { parent == "/" ? "/" + name : parent + "/" + name }

    enum Resolution: Sendable, Equatable {
        case found(RemovalTarget)
        /// The folder it was in is gone, so the item is too.
        case absent
        /// A standard or foreign place, however it was spelled or reached.
        case refused
        /// The folder it is in could not be looked at; the error number says why.
        case unreadable(Int32)
    }

    /// `placement` judges the path as written; `realPlacement`, made from the same environment
    /// with its links resolved, judges where the path really leads. `folders`, shared by the items
    /// of one list, asks `realpath` about each folder once.
    static func resolve(_ path: String, placement: PlacementResolver, realPlacement: PlacementResolver,
                        folders: FolderLookup? = nil) -> Resolution {
        // The text first: "Preferences/", "Library//Preferences" or a ".." must not pass for another place.
        guard let clean = PathText.normalized(path), clean != "/", !placement.isProtected(clean) else { return .refused }
        let parentText = (clean as NSString).deletingLastPathComponent
        let name = (clean as NSString).lastPathComponent
        let parent: String
        switch folders?.answer(for: parentText) ?? FolderLookup.look(parentText) {
        case .real(let real):
            parent = real
        case .failed(let code):
            return code == ENOENT || code == ENOTDIR ? .absent : .unreadable(code)
        }
        let target = RemovalTarget(parent: parent, name: name)
        // Then the place the links lead to: a folder that is a link to ~/Library makes
        // "<folder>/Preferences" the user's Preferences folder.
        guard !realPlacement.isProtected(target.path) else { return .refused }
        return .found(target)
    }
}

/// What `realpath` said about each folder, kept while the items of one list are pinned down.
///
/// A thousand files in one folder would otherwise ask the same question a thousand times, and
/// `realpath` is most of what pinning an item down costs. The answers are kept only for those few
/// moments before anything is removed: one answer per folder is as good as one per item, since
/// whatever the folder becomes after that is checked again where it matters (root enters the
/// folder with `cd -P` and compares `pwd -P`).
final class FolderLookup: Sendable {
    enum Answer: Sendable, Equatable {
        case real(String)
        /// `realpath` failed with this error number.
        case failed(Int32)
    }

    private let known = OSAllocatedUnfairLock(initialState: [String: Answer]())

    func answer(for folder: String) -> Answer {
        if let answer = known.withLock({ $0[folder] }) { return answer }
        let answer = Self.look(folder)
        known.withLock { $0[folder] = answer }
        return answer
    }

    static func look(_ folder: String) -> Answer {
        guard let resolved = realpath(folder, nil) else { return .failed(errno) }
        defer { free(resolved) }
        return .real(String(cString: resolved))
    }
}

extension ScanEnvironment {
    /// The same machine with its root, home and temporary folders written as real paths, links
    /// resolved: "/var/folders/…" is "/private/var/folders/…", and a home folder may be a link.
    /// What `RemovalTarget` finds on disk is judged against these.
    var resolvingLinks: ScanEnvironment {
        func real(_ path: String) -> String {
            guard let resolved = realpath(path, nil) else { return path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return ScanEnvironment(systemRoot: systemRoot.isEmpty ? "" : real(systemRoot), home: real(home),
                               userTemp: userTemp.map(real), userCache: userCache.map(real), uid: uid)
    }
}

/// Whether something is at a path, telling "nothing there" apart from "could not look".
enum Presence: Sendable, Equatable {
    case present
    case absent
    /// The path could not be checked, for example because a folder on the way is closed to the user.
    case unknown

    init(path: String) {
        var info = stat()
        if lstat(path, &info) == 0 {
            self = .present
        } else {
            self = errno == ENOENT || errno == ENOTDIR ? .absent : .unknown
        }
    }
}

/// What lies inside an item, looked at before anything in it is changed.
struct TreeSurvey: Sendable, Equatable {
    /// Something in the tree carries a lock that only root may set. Removing the rest would
    /// leave the folder half empty, and root lifting the lock would undo the administrator's
    /// or the system's decision, so such an item is refused as a whole.
    var hasSystemLock = false
    /// Everything in the tree belongs to the user, so their own locks and modes may be lifted.
    var ownedByUser = true
    /// Every folder in the tree could be read; otherwise the two answers above are only partial.
    var complete = true
    /// Some folder of the user's own is closed even to them. What it holds is unknown until it is
    /// opened, so the tree has to be looked at again before anything in it is removed.
    var hasClosedFolders = false

    /// "restricted" (system integrity protection), "sunlnk", and the administrator's "schg" and "sappnd".
    static let systemLocks = UInt32(SF_RESTRICTED | SF_NOUNLINK | SF_IMMUTABLE | SF_APPEND)

    static func of(_ path: String, uid: uid_t) -> TreeSurvey {
        var survey = TreeSurvey()
        var info = stat()
        guard lstat(path, &info) == 0 else {
            survey.complete = false
            return survey
        }
        survey.note(info, uid: uid)
        guard (info.st_mode & S_IFMT) == S_IFDIR, !survey.hasSystemLock else { return survey }

        guard let cPath = strdup(path) else { survey.complete = false; return survey }
        defer { free(cPath) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let stream = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR, nil) else {
            survey.complete = false
            return survey
        }
        defer { fts_close(stream) }
        while let entry = fts_read(stream) {
            switch Int32(entry.pointee.fts_info) {
            case FTS_DP:
                continue
            case FTS_DNR:
                // A folder of the user's own closed to themselves can be opened; anyone else's cannot.
                if entry.pointee.fts_statp?.pointee.st_uid == uid {
                    survey.hasClosedFolders = true
                } else {
                    survey.complete = false
                }
            case FTS_ERR, FTS_NS:
                survey.complete = false
            default:
                break
            }
            if let status = entry.pointee.fts_statp { survey.note(status.pointee, uid: uid) }
            if survey.hasSystemLock { break }
        }
        return survey
    }

    private mutating func note(_ info: stat, uid: uid_t) {
        if info.st_flags & Self.systemLocks != 0 { hasSystemLock = true }
        if info.st_uid != uid { ownedByUser = false }
    }
}

/// The user's own locks and read-only modes, lifted from their own files so that these can be
/// removed without a password, and put back as they were when the removal fails after all.
///
/// Without the putting back, a removal that fails on something deeper, or a password prompt
/// the user cancels, would leave a tree of theirs open to change that they had closed.
struct Unlocking {
    private struct Change {
        var path: String
        var mode: mode_t?
        var flags: UInt32?
    }

    private var changes: [Change] = []

    /// The user's locks, "uchg" and "uappnd".
    private static let userLocks = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// Opens up `path` and, with `wholeTree`, everything inside it. Moving an item to the Trash
    /// needs only the item itself: a folder that is read-only cannot move to another folder, but
    /// what is inside it moves along whatever its modes.
    static func open(_ path: String, wholeTree: Bool) -> Unlocking {
        var unlocking = Unlocking()
        var info = stat()
        guard lstat(path, &info) == 0 else { return unlocking }
        unlocking.lift(path, info)
        guard wholeTree, (info.st_mode & S_IFMT) == S_IFDIR, let cPath = strdup(path) else { return unlocking }
        defer { free(cPath) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let stream = fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return unlocking }
        defer { fts_close(stream) }
        while let entry = fts_read(stream) {
            // The top was opened above. A folder is opened on the way down, before its contents
            // are read, so that a folder the user closed to themselves can be entered.
            guard entry.pointee.fts_level > 0, let status = entry.pointee.fts_statp else { continue }
            switch Int32(entry.pointee.fts_info) {
            case FTS_D, FTS_F, FTS_DNR:
                unlocking.lift(String(cString: entry.pointee.fts_path), status.pointee)
            default:
                break
            }
        }
        return unlocking
    }

    private mutating func lift(_ path: String, _ info: stat) {
        var change = Change(path: path)
        if info.st_flags & Self.userLocks != 0 {
            change.flags = info.st_flags
            lchflags(path, info.st_flags & ~Self.userLocks)
        }
        // Removing a file asks nothing of its own mode; a folder must be open to have its
        // contents removed, and writable to move to another folder.
        let wanted: mode_t = (info.st_mode & S_IFMT) == S_IFDIR ? S_IRWXU : 0
        if info.st_mode & wanted != wanted {
            change.mode = info.st_mode & 0o7777
            chmod(path, (info.st_mode & 0o7777) | wanted)
        }
        if change.flags != nil || change.mode != nil { changes.append(change) }
    }

    /// Puts every lock and mode back, deepest first: a folder closed again first would keep
    /// the way to what is inside it shut.
    func restore() {
        for change in changes.reversed() {
            if let mode = change.mode { chmod(change.path, mode) }
            if let flags = change.flags { lchflags(change.path, flags) }
        }
    }
}

/// Write access to a folder of the user's own that they made read-only, lent for one removal.
///
/// A program can make its own folder read-only so that removing what is inside looks as if it
/// needed administrator rights. The user may open their own folder, so no password is asked
/// for and root never works in a folder the user controls.
struct ParentAccess {
    private var descriptor: Int32 = -1
    private var originalMode: mode_t = 0

    /// Nil when the folder is not the user's and not writable for them, or carries a lock:
    /// then only root can help.
    static func open(_ folder: String, uid: uid_t) -> ParentAccess? {
        if access(folder, W_OK | X_OK) == 0 { return ParentAccess() }
        // The descriptor holds on to the folder itself, so the folder that is opened and closed
        // again is this one even if another is put under its name meanwhile. A folder closed
        // to reading is still reached for its mode through an event-only descriptor.
        var descriptor = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 && errno == EACCES {
            descriptor = Darwin.open(folder, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == uid,
              info.st_flags & (UInt32(UF_IMMUTABLE | UF_APPEND) | TreeSurvey.systemLocks) == 0,
              fchmod(descriptor, (info.st_mode & 0o7777) | S_IRWXU) == 0 else {
            Darwin.close(descriptor)
            return nil
        }
        return ParentAccess(descriptor: descriptor, originalMode: info.st_mode & 0o7777)
    }

    private init() {}

    private init(descriptor: Int32, originalMode: mode_t) {
        self.descriptor = descriptor
        self.originalMode = originalMode
    }

    /// Gives the folder its own mode back.
    func close() {
        guard descriptor >= 0 else { return }
        fchmod(descriptor, originalMode)
        Darwin.close(descriptor)
    }
}
