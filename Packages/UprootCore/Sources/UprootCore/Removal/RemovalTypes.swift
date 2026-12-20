import Foundation

/// What happens to files and folders when they are removed.
public enum RemovalMode: String, Sendable, Codable, CaseIterable {
    /// Move to the Trash, from where they can be put back.
    case trash
    /// Delete at once.
    case permanent
}

/// Why something could not be removed.
public enum RemovalFailure: Sendable, Codable, Hashable {
    /// The system refused even with administrator rights; usually the app lacks Full Disk Access.
    case accessDenied
    /// Administrator rights were needed and there was no way to ask for them.
    case adminUnavailable
    /// A folder macOS or many programs rely on, such as ~/Library/Preferences, or something the
    /// system has marked as not to be removed. The remover does not touch these.
    case protectedLocation
    /// The folder the item was in was replaced, for example by a link, while the password prompt
    /// was open. Root removes nothing then: it might be somewhere else entirely by now.
    case locationChanged
    /// The process was sent SIGKILL and is running all the same.
    case stillRunning
    /// The system or a tool gave this explanation.
    case message(String)
}

/// What became of one item.
public struct RemovalOutcome: Sendable, Codable, Identifiable, Hashable {
    public enum Status: Sendable, Codable, Hashable {
        case trashed(location: String?)
        case deleted
        case terminated
        case ejected
        case forgotten
        /// It was not there any more when its turn came.
        case alreadyGone
        case failed(RemovalFailure)
        /// The user dismissed the password prompt.
        case cancelled
        /// It was removed and something put it back within moments.
        case reappeared
    }

    public var id: String
    public var name: String
    public var path: String
    public var kind: ItemKind
    public var status: Status
    public var usedAdmin: Bool
    public var size: Int64?
    /// For an item moved to the Trash: which file there it became. "Put Back" moves that file
    /// and no other, whatever the journal has come to say since. Nil in journals written before
    /// this was recorded, and for everything that did not go to the Trash.
    public var trashStamp: TrashStamp?

    public var succeeded: Bool {
        switch status {
        case .trashed, .deleted, .terminated, .ejected, .forgotten, .alreadyGone: true
        case .failed, .cancelled, .reappeared: false
        }
    }
}

/// Says which file a path names: the volume, the file's number on it and when it was created.
/// A file put in another's place under the same name has a different stamp.
public struct TrashStamp: Sendable, Codable, Hashable {
    public var device: Int64
    public var inode: UInt64
    /// Creation time in nanoseconds since 1970, so that a reused file number does not pass.
    public var created: Int64

    public init(device: Int64, inode: UInt64, created: Int64) {
        self.device = device
        self.inode = inode
        self.created = created
    }

    /// The stamp of what is at `path` itself, not following a link; nil when nothing is there.
    public init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        self.init(info)
    }

    init(_ info: stat) {
        self.init(device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                  created: Int64(info.st_birthtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_birthtimespec.tv_nsec))
    }
}

public struct RemovalReport: Sendable, Codable {
    public var mode: RemovalMode
    public var date: Date
    public var outcomes: [RemovalOutcome]

    public var succeeded: [RemovalOutcome] { outcomes.filter(\.succeeded) }
    public var problems: [RemovalOutcome] { outcomes.filter { !$0.succeeded } }

    /// Bytes taken off the disk, or moved to the Trash. What was already gone freed nothing.
    public var bytesRemoved: Int64 {
        outcomes.reduce(0) { total, outcome in
            switch outcome.status {
            case .trashed, .deleted: total + (outcome.size ?? 0)
            default: total
            }
        }
    }
}

public struct RemovalProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case removing
        /// The password prompt is on screen.
        case waitingForAdministrator
        /// Checking that what was removed stays gone.
        case verifying
    }

    public var phase: Phase
    public var completed: Int
    public var total: Int
    public var currentName: String
}

public enum ElevationError: Error, Sendable {
    /// The user dismissed the password prompt.
    case cancelled
    case failed(String)
}

/// Runs a shell script with administrator rights. The app supplies the real thing; tests supply a stand-in.
public protocol PrivilegeElevator: Sendable {
    /// Runs `script` with /bin/sh as root and returns what it printed.
    func runAsRoot(script: String) async throws -> String
}
