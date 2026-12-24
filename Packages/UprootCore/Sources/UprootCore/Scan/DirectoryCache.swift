import Foundation
import os

/// What earlier scans read from each folder, kept so that the next scan in the same session
/// need not read an unchanged folder again.
///
/// A folder's modification and status-change times move whenever an entry is added, removed or
/// renamed in it, or its permissions change. So a folder whose `lstat` still shows the same
/// volume, file number and both times holds what it held: the scan takes the names from here
/// instead of opening the folder, reading it and closing it. Anything that differs, and every
/// folder that could not be read, goes the usual way. What lies deeper is checked folder by
/// folder in the same manner, so a change anywhere below is seen where it happened.
///
/// The cache keeps names, entry types and file numbers only, at most `limit` bytes of them; past
/// that it stops taking new folders. `removeAll()` gives the memory back, for example when macOS
/// says it is short of memory.
public final class DirectoryCache: @unchecked Sendable {
    /// One folder as an earlier scan read it.
    struct Listing: Sendable {
        var device: dev_t
        var inode: ino_t
        var modifiedSeconds: Int
        var modifiedNanoseconds: Int
        var changedSeconds: Int
        var changedNanoseconds: Int
        /// The names one after another; `ends[i]` is where the i-th name stops.
        var names: [UInt8] = []
        var ends: [Int] = []
        var types: [EntryType] = []
        var inodes: [ino_t] = []

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }

        /// Whether `info` describes the very folder this listing was read from, unchanged since.
        func matches(_ info: stat) -> Bool {
            device == info.st_dev && inode == info.st_ino
                && modifiedSeconds == info.st_mtimespec.tv_sec && modifiedNanoseconds == info.st_mtimespec.tv_nsec
                && changedSeconds == info.st_ctimespec.tv_sec && changedNanoseconds == info.st_ctimespec.tv_nsec
        }

        mutating func append(name: UnsafeBufferPointer<UInt8>, type: EntryType, inode: ino_t) {
            names.append(contentsOf: name)
            ends.append(names.count)
            types.append(type)
            inodes.append(inode)
        }

        var count: Int { ends.count }

        /// A rough count of the memory the listing takes.
        var byteCount: Int {
            let perEntry = MemoryLayout<Int>.size + MemoryLayout<EntryType>.size + MemoryLayout<ino_t>.size
            return names.count + ends.count * perEntry + 96
        }
    }

    private struct State {
        var listings: [String: Listing] = [:]
        var bytes = 0
        var hits = 0
    }

    private let limit: Int
    /// How many seconds must have passed since a folder last changed before it is kept.
    private let settling: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `settling` is for tests on APFS, whose times have nanoseconds: a fixture is made a moment
    /// before it is scanned.
    public init(limit: Int = 200 * 1024 * 1024, settling: Int = 2) {
        self.limit = limit
        self.settling = settling
    }

    /// The listing of `path` if it is still what `info` shows.
    func listing(for path: String, matching info: stat) -> Listing? {
        state.withLock { state in
            guard let listing = state.listings[path], listing.matches(info) else { return nil }
            state.hits += 1
            return listing
        }
    }

    func store(_ listing: Listing, for path: String) {
        // A folder changed within the last couple of seconds may change again within the same
        // tick of its clock: HFS+ keeps whole seconds, exFAT two. Its times would then still
        // match a listing that misses the change, so such a folder is read again next time.
        let now = time(nil)
        guard now - max(listing.modifiedSeconds, listing.changedSeconds) >= settling else { return }
        let size = listing.byteCount + path.utf8.count
        state.withLock { state in
            let previous = state.listings[path].map { $0.byteCount + path.utf8.count } ?? 0
            guard state.bytes - previous + size <= limit else {
                // The old listing will never match again; it must not keep its share either.
                if state.listings.removeValue(forKey: path) != nil { state.bytes -= previous }
                return
            }
            state.listings[path] = listing
            state.bytes += size - previous
        }
    }

    public func removeAll() {
        state.withLock { $0 = State() }
    }

    /// How many folders were answered from the cache; for tests and measurements.
    var hitCount: Int { state.withLock { $0.hits } }
    var folderCount: Int { state.withLock { $0.listings.count } }
    var storedBytes: Int { state.withLock { $0.bytes } }
}
