import Foundation

/// Measures how much disk space files and folders take.
public enum DiskUsage {
    /// Allocated bytes are a lower bound if the walk could not read part of the tree.
    public struct Measurement: Sendable, Equatable {
        public var bytes: Int64
        public var isComplete: Bool
        public var hasCloudOnlyFiles: Bool

        fileprivate static let unknown = Measurement(isComplete: false)

        fileprivate init(bytes: Int64 = 0, isComplete: Bool = true, hasCloudOnlyFiles: Bool = false) {
            self.bytes = bytes
            self.isComplete = isComplete
            self.hasCloudOnlyFiles = hasCloudOnlyFiles
        }

        /// A placeholder's logical size says nothing about space occupied locally.
        init(allocatedBytes: Int64, flags: UInt32) {
            let dataless = flags & UInt32(SF_DATALESS) != 0
            self.init(bytes: dataless ? 0 : allocatedBytes, hasCloudOnlyFiles: dataless)
        }

        fileprivate init(_ info: stat) {
            self.init(allocatedBytes: Int64(info.st_blocks) * 512, flags: info.st_flags)
        }

        /// A failed directory read affects every containing item, but none of its siblings.
        mutating func include(_ child: Measurement) {
            bytes += child.bytes
            isComplete = isComplete && child.isComplete
            hasCloudOnlyFiles = hasCloudOnlyFiles || child.hasCloudOnlyFiles
        }

        mutating func recordError(_ code: Int32) {
            isComplete = false
            if code == EDEADLK { hasCloudOnlyFiles = true }
        }
    }

    /// The synchronous single-item entry point is for callers already on a background thread.
    public static func allocatedSize(atPath path: String) -> Int64 {
        walk(root: path, nested: [])[path]?.bytes ?? 0
    }

    /// An incomplete total must not appear as an empty folder in the original size-only interface.
    @concurrent
    public static func sizes(of items: [FoundItem]) async -> [String: Int64] {
        await measure(items).compactMapValues { $0.isComplete ? $0.bytes : nil }
    }

    /// Independent roots run in parallel. Each nested result comes from its root's single walk.
    @concurrent
    public static func measure(_ items: [FoundItem]) async -> [String: Measurement] {
        let onDisk = items.filter(\.isOnDisk)
        let paths = Set(onDisk.map { $0.path[...] })
        var groups = [Substring: Set<String>]()
        for path in paths {
            if Task.isCancelled { return [:] }
            var root = path
            var current = path
            while let slash = current.utf8.lastIndex(of: UInt8(ascii: "/")) {
                current = current[..<slash]
                if paths.contains(current) { root = current }
            }
            if root != path {
                groups[root, default: []].insert(String(path))
            } else if groups[root] == nil {
                groups[root] = []
            }
        }

        return await withTaskGroup(of: [String: Measurement].self) { group in
            var pending = groups.makeIterator()
            let limit = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
            var measured = [String: Measurement]()
            func startNext() {
                guard !Task.isCancelled, let (root, nested) = pending.next() else { return }
                group.addTask { walk(root: String(root), nested: nested) }
            }
            for _ in 0..<min(limit, groups.count) { startNext() }
            while let result = await group.next() {
                measured.merge(result) { first, _ in first }
                if Task.isCancelled { group.cancelAll(); break }
                startNext()
            }
            var byID = [String: Measurement]()
            for item in onDisk { byID[item.id] = measured[item.path] ?? .unknown }
            return byID
        }
    }

    /// This whole scope is synchronous so the pool thread gets its own policy back, even on cancellation.
    private static func walk(root: String, nested: Set<String>) -> [String: Measurement] {
        #if DEBUG
        dispatchPrecondition(condition: .notOnQueue(.main))
        #endif
        guard !Task.isCancelled else { return [:] }
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0,
              setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            return [root: .unknown]
        }
        defer { setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }

        var info = stat()
        guard lstat(root, &info) == 0 else {
            return [root: Measurement(isComplete: false, hasCloudOnlyFiles: errno == EDEADLK)]
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { return [root: Measurement(info)] }

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 * 1024, alignment: 8)
        defer { buffer.deallocate() }
        let parents = Set(nested.compactMap { path in
            path.utf8.lastIndex(of: UInt8(ascii: "/")).map { path[..<$0] }
        })
        var tree = Tree(device: info.st_dev, nested: nested, parents: parents, buffer: buffer)
        tree.visit(root)
        return tree.results
    }

    /// Keep the parent open while visiting children, without recursing on the worker's call stack.
    private struct Directory {
        let path: String
        let descriptor: Int32
        var total: Measurement
        var children: [String] = []
    }

    /// A directory contributes its total to its parent once, after its children have been measured.
    private struct Tree {
        let device: dev_t
        let nested: Set<String>
        /// Files in other directories can be counted without decoding their names.
        let parents: Set<Substring>
        let buffer: UnsafeMutableRawBufferPointer
        var results = [String: Measurement]()
        var visited = 0

        mutating func visit(_ root: String) {
            var stack = [openDirectory(root, name: root, parent: AT_FDCWD)]
            while var directory = stack.popLast() {
                if Task.isCancelled {
                    directory.total.isComplete = false
                } else if let name = directory.children.popLast() {
                    let path = directory.path + "/" + name
                    stack.append(directory)
                    stack.append(openDirectory(path, name: name, parent: directory.descriptor))
                    continue
                }
                // Cancellation also unwinds the stack and closes every descriptor.
                if directory.descriptor >= 0 { close(directory.descriptor) }
                if stack.isEmpty || nested.contains(directory.path) { results[directory.path] = directory.total }
                if !stack.isEmpty { stack[stack.count - 1].total.include(directory.total) }
            }
        }

        /// Open children relative to their parent so a replacement link cannot redirect the walk.
        private mutating func openDirectory(_ path: String, name: String, parent: Int32) -> Directory {
            let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            var directory = Directory(path: path, descriptor: descriptor, total: .unknown)
            var info = stat()
            guard descriptor >= 0, fstat(descriptor, &info) == 0 else {
                directory.total.recordError(errno)
                return directory
            }
            directory.total = Measurement(info)
            guard info.st_dev == device else { return directory }
            // Finish reading this directory before reusing the same buffer for a child.
            directory.children = read(descriptor, path: path, total: &directory.total)
            return directory
        }

        /// The kernel returns the allocated sizes in batches, including resource forks.
        private mutating func read(_ descriptor: Int32, path: String, total: inout Measurement) -> [String] {
            var attributes = attrlist()
            attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attributes.commonattr = Entry.required | UInt32(ATTR_CMN_ERROR)
            attributes.fileattr = UInt32(ATTR_FILE_ALLOCSIZE)
            var children = [String]()
            let needsNames = parents.contains(path[...])
            while true {
                let count = getattrlistbulk(descriptor, &attributes, buffer.baseAddress, buffer.count, 0)
                if count < 0 { total.recordError(errno) }
                if count <= 0 { return children }

                var offset = 0
                for _ in 0..<count {
                    visited += 1
                    if visited & 0x3FF == 0, Task.isCancelled {
                        total.isComplete = false
                        return children
                    }
                    guard let entry = Entry(buffer: buffer, offset: offset) else {
                        total.isComplete = false
                        return children
                    }
                    offset += entry.length
                    let (isDirectory, size) = entry.metadata(in: descriptor)
                    if isDirectory {
                        if size.hasCloudOnlyFiles { total.hasCloudOnlyFiles = true }
                        guard let name = entry.name else { total.isComplete = false; continue }
                        children.append(name)
                    } else {
                        total.include(size)
                        if needsNames, let name = entry.name {
                            let child = path + "/" + name
                            if nested.contains(child) { results[child] = size }
                        }
                    }
                }
            }
        }
    }

    /// A single getattrlistbulk record. Darwin packs these fields on four-byte boundaries.
    private struct Entry {
        static let required = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS)
        let record: UnsafeRawBufferPointer
        let attributes: attribute_set_t
        let error: Int32
        let nameOffset: Int

        var length: Int { record.count }

        init?(buffer: UnsafeMutableRawBufferPointer, offset: Int) {
            guard buffer.count - offset >= 4 else { return nil }
            let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            // The length and attribute_set_t precede the optional error, name reference, type and flags.
            guard length >= 28, length <= buffer.count - offset else { return nil }
            record = UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(buffer)[offset..<(offset + length)])
            attributes = record.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            let hasError = attributes.commonattr & UInt32(ATTR_CMN_ERROR) != 0
            error = hasError ? record.loadUnaligned(fromByteOffset: 24, as: Int32.self) : 0
            nameOffset = hasError ? 28 : 24
        }

        /// Only use fixed offsets when all the preceding fields were returned. A volume may omit
        /// an unsupported attribute, in which case we query just that entry without following links.
        func metadata(in descriptor: Int32) -> (isDirectory: Bool, size: Measurement) {
            if error != 0 { return (false, Measurement(isComplete: false, hasCloudOnlyFiles: error == EDEADLK)) }
            if attributes.commonattr & Self.required == Self.required, length >= nameOffset + 16 {
                let type = record.loadUnaligned(fromByteOffset: nameOffset + 8, as: UInt32.self)
                let flags = record.loadUnaligned(fromByteOffset: nameOffset + 12, as: UInt32.self)
                if type == VDIR.rawValue || flags & UInt32(SF_DATALESS) != 0 {
                    return (type == VDIR.rawValue, Measurement(allocatedBytes: 0, flags: flags))
                }
                if attributes.fileattr & UInt32(ATTR_FILE_ALLOCSIZE) != 0, length >= nameOffset + 24 {
                    let bytes = record.loadUnaligned(fromByteOffset: nameOffset + 16, as: Int64.self)
                    return (false, Measurement(allocatedBytes: bytes, flags: flags))
                }
            }
            guard let name else { return (false, .unknown) }
            var info = stat()
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                return (false, Measurement(isComplete: false, hasCloudOnlyFiles: errno == EDEADLK))
            }
            return (info.st_mode & S_IFMT == S_IFDIR, Measurement(info))
        }

        /// The name reference is relative to itself and its length includes the terminating zero.
        var name: String? {
            guard attributes.commonattr & UInt32(ATTR_CMN_NAME) != 0, length >= nameOffset + 8 else { return nil }
            let reference = record.loadUnaligned(fromByteOffset: nameOffset, as: attrreference_t.self)
            let start = nameOffset + Int(reference.attr_dataoffset)
            let count = Int(reference.attr_length)
            guard start >= nameOffset + 8, count > 1, start + count <= length, record[start + count - 1] == 0 else {
                return nil
            }
            return String(bytes: record[start..<(start + count - 1)], encoding: .utf8)
        }
    }
}
