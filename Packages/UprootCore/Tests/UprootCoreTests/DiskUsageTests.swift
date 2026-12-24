import Foundation
import Testing
@testable import UprootCore

/// Checks disk accounting on temporary files, including entries that are themselves results.
@Suite(.serialized) struct DiskUsageTests {
    @Test func nestedItemsMatchSeparateWalks() async throws {
        let f = try Fixture()
        let vendor = f.user("Library/Application Support/Acme")
        let product = vendor + "/Products/Widget.app"
        try f.bundle(product, identifier: "dev.acme.widget")
        let file = try f.file(product + "/Contents/Resources/Notes")
        let sibling = try f.file(vendor + "/Products/Widget.app2/Notes")
        try FileManager.default.linkItem(atPath: file, toPath: vendor + "/Hard link")
        try #require(mkfifo(vendor + "/Pipe", 0o600) == 0)
        try f.file(vendor + "/Empty", "")
        let link = vendor + "/Alias"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: product)
        let items = [f.diskItem(file, .file), f.diskItem(link, .symlink), f.diskItem(sibling, .file),
                     f.diskItem(product, .bundle), f.diskItem(vendor, .folder), f.diskItem(vendor + "/Products", .folder)]
        let sizes = await DiskUsage.sizes(of: items + [f.diskItem(vendor, .process)])
        #expect(sizes.count == items.count)
        for item in items {
            let expected = try referenceSize(item.path)
            #expect(sizes[item.id] == expected, "\(f.environment.display(item.path))")
            #expect(sizes[item.id] == DiskUsage.allocatedSize(atPath: item.path), "\(f.environment.display(item.path))")
        }
    }

    /// Simulate the metadata returned by the file system without touching iCloud.
    @Test func datalessEntriesHaveNoLocalBytesAndRemainVisibleInParentTotals() {
        let placeholder = DiskUsage.Measurement(allocatedBytes: 8192, flags: UInt32(SF_DATALESS))
        #expect(placeholder.bytes == 0)
        #expect(placeholder.hasCloudOnlyFiles)
        #expect(placeholder.isComplete)
        var folder = DiskUsage.Measurement(allocatedBytes: 4096, flags: 0)
        folder.include(placeholder)
        #expect(folder.bytes == 4096)
        #expect(folder.hasCloudOnlyFiles)
        #expect(folder.isComplete)

        var failed = DiskUsage.Measurement(allocatedBytes: 0, flags: 0)
        failed.recordError(EDEADLK)
        #expect(failed.hasCloudOnlyFiles)
        folder.include(failed)
        #expect(!folder.isComplete)
        #expect(folder.bytes == 4096)
    }

    @Test func cancellationBeforeMeasurementLeavesNoSizes() async throws {
        let f = try Fixture()
        let item = f.diskItem(f.home, .folder)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await DiskUsage.sizes(of: [item])
        }
        #expect(await task.value.isEmpty)
    }

    /// An unreadable branch leaves a partial total for its ancestors and a complete one for its siblings.
    @Test func unreadableFolderIsNotEmpty() async throws {
        let f = try Fixture()
        let vendor = f.user("Library/Application Support/Acme")
        let blocked = vendor + "/Product/Private"
        try f.file(blocked + "/Hidden")
        let readable = try f.file(vendor + "/Public")
        let empty = vendor + "/Empty"
        try f.directory(empty)
        try #require(chmod(blocked, 0) == 0)
        defer { chmod(blocked, 0o755) }
        let items = [f.diskItem(vendor, .folder), f.diskItem(blocked, .folder), f.diskItem(readable, .file),
                     f.diskItem(empty, .folder), f.diskItem(vendor + "/Gone", .file)]
        let measured = await DiskUsage.measure(items)
        #expect(measured[blocked]?.isComplete == false)
        #expect(measured[vendor]?.isComplete == false)
        #expect(measured[vendor]?.hasCloudOnlyFiles == false)
        #expect(measured[vendor + "/Gone"]?.isComplete == false)
        #expect(measured[readable]?.isComplete == true)
        #expect(measured[vendor]?.bytes == measured[readable]?.bytes)
        #expect(measured[empty]?.isComplete == true)
        let sizes = await DiskUsage.sizes(of: items)
        #expect(sizes[blocked] == nil)
        #expect(sizes[vendor] == nil)
        #expect(sizes[empty] == measured[empty]?.bytes)
    }

    /// The application starts size work on the main actor, including in the new Swift 6.2 isolation mode.
    @MainActor @Test func mainActorCanRequestSizes() async throws {
        let f = try Fixture()
        let file = try f.file(f.user("One"))
        var other = f.diskItem(file, .file)
        other.id = "second"
        let sizes = await DiskUsage.sizes(of: [f.diskItem(file, .file), other])
        #expect(sizes.count == 2)
        #expect(sizes[file] == sizes[other.id])
    }

    @Test func threadPolicyIsRestoredAfterSuccessAndFailure() throws {
        let f = try Fixture()
        let file = try f.file(f.user("One"))
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        try #require(previous >= 0)
        #expect(DiskUsage.allocatedSize(atPath: f.home) > 0)
        #expect(getiopolicy_np(policy, IOPOL_SCOPE_THREAD) == previous)
        #expect(DiskUsage.allocatedSize(atPath: file + "/Missing") == 0)
        #expect(getiopolicy_np(policy, IOPOL_SCOPE_THREAD) == previous)
    }

    #if !DEBUG
    @Test func measureProductFolders() async throws {
        let f = try Fixture()
        let vendor = f.user("Library/Application Support/Acme")
        var items = [f.diskItem(vendor, .folder)]
        for index in 0..<20 {
            let path = vendor + "/Product \(index)"
            try f.populate(path, count: 500)
            items.append(f.diskItem(path, .folder))
        }
        let expected = Dictionary(uniqueKeysWithValues: items.map { ($0.id, DiskUsage.allocatedSize(atPath: $0.path)) })
        let clock = ContinuousClock()
        for run in 1...3 {
            let start = clock.now
            let sizes = await DiskUsage.sizes(of: items)
            print("AUDIT nested \(run) \(start.duration(to: clock.now))")
            #expect(sizes == expected)
        }
    }

    @Test func measureHundredThousandFiles() throws {
        let f = try Fixture()
        let folder = f.user("Large")
        try f.populate(folder, count: 100_000)
        let clock = ContinuousClock()
        for run in 1...3 {
            let start = clock.now
            let bytes = try referenceSize(folder)
            let middle = clock.now
            let bulk = DiskUsage.allocatedSize(atPath: folder)
            print("AUDIT flat \(run) fts \(start.duration(to: middle)) bulk \(middle.duration(to: clock.now))" +
                  " bytes \(bytes) bulkBytes \(bulk)")
            #expect(bytes == bulk)
        }
    }
    #endif

    /// The original physical walk is an independent check on the kernel's bulk allocation attributes.
    private func referenceSize(_ path: String) throws -> Int64 {
        let pointer = try #require(strdup(path))
        defer { free(pointer) }
        var arguments: [UnsafeMutablePointer<CChar>?] = [pointer, nil]
        let stream = try #require(fts_open(&arguments, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil))
        defer { fts_close(stream) }
        var total: Int64 = 0
        while let entry = fts_read(stream) {
            switch Int32(entry.pointee.fts_info) {
            case FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT, FTS_D:
                guard let status = entry.pointee.fts_statp else { throw CocoaError(.fileReadUnknown) }
                total += Int64(status.pointee.st_blocks) * 512
            case FTS_DP:
                continue
            default:
                throw CocoaError(.fileReadUnknown)
            }
        }
        return total
    }
}

extension Fixture {
    fileprivate func diskItem(_ path: String, _ kind: ItemKind) -> FoundItem {
        FoundItem(id: kind == .process ? "pid:123" : path, kind: kind, path: path,
                  name: (path as NSString).lastPathComponent, category: .appData, relevance: .high,
                  reasons: [], locationTitle: "Acme")
    }

    #if !DEBUG
    /// Writes a byte to most files so the test measures allocated blocks as well as empty entries.
    fileprivate func populate(_ path: String, count: Int) throws {
        try directory(path)
        for index in 0..<count {
            let descriptor = open(path + "/\(index)", O_CREAT | O_EXCL | O_WRONLY, 0o600)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { close(descriptor) }
            if index % 5 != 0, write(descriptor, "x", 1) != 1 { throw CocoaError(.fileWriteUnknown) }
        }
    }
    #endif
}
