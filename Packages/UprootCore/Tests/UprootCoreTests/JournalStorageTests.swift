import Foundation
import Testing
@testable import UprootCore

/// Exercises the journal on a temporary disk, including files left by earlier builds.
@Suite struct JournalStorageTests {
    private func entry(_ number: Int, objects: Int = 0) -> HistoryEntry {
        let outcomes = (0..<objects).map { index in
            let name = "t\(index).db"
            let path = "/Users/jo/Library/Caches/Terrain/\(name)"
            return RemovalOutcome(id: path, name: name, path: path, kind: .file,
                                  status: .trashed(location: "/Users/jo/.Trash/\(name)"), usedAdmin: false)
        }
        let date = Date(timeIntervalSince1970: 1_790_000_000 + Double(number))
        return HistoryEntry(query: SearchQuery(products: ["Terrain"]),
                            report: RemovalReport(mode: .trash, date: date, outcomes: outcomes))
    }

    /// Reproduce the list written by a build that shared one file between all removals.
    private func legacyData(_ entries: [HistoryEntry]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(entries)
    }

    private func files(in f: Fixture) throws -> [URL] {
        let directory = URL(fileURLWithPath: f.sys("/history"))
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// A delayed write still belongs at the time of the removal, even across a restart.
    @Test func reportDatesDetermineOrderAndEviction() throws {
        let f = try Fixture()
        let folder = URL(fileURLWithPath: f.root)
        let store = HistoryStore(folder: folder)
        let records = (0..<202).map { entry($0) }
        for record in records.prefix(200).reversed() {
            try #require(store.append(record))
        }
        let original = try files(in: f)
        try #require(original.count == 200)
        try #require(store.append(records[201]))
        try #require(store.append(records[200]))
        let remaining = try files(in: f)
        let expected = records.dropFirst(2).reversed().map(\.id)
        #expect(HistoryStore(folder: folder).entries().map(\.id) == expected)
        #expect(remaining.count == 200)
        for (file, id) in zip(remaining, expected) {
            #expect(file.lastPathComponent.hasSuffix("-\(id.uuidString).json"))
        }
        for old in original.suffix(2) {
            #expect(Presence(path: old.path) == .absent)
        }
    }

    /// A report loaded from JSON has lost its fractional seconds. A restore still updates
    /// the original file, leaves its neighbour alone and cannot undo a concurrent clear.
    @Test func replaceOnlyUpdatesTheExistingRecord() throws {
        let f = try Fixture()
        let store = HistoryStore(folder: URL(fileURLWithPath: f.root))
        var first = entry(1, objects: 2)
        first.report.date.addTimeInterval(0.25)
        var second = entry(1)
        second.report.date.addTimeInterval(0.75)
        try #require(store.append(second))
        try #require(store.append(first))
        let before = try files(in: f)
        let neighbour = try #require(before.first)
        let stamp = try #require(TrashStamp(path: neighbour.path))
        var restored = try #require(store.entries().last)
        try #require(restored.id == first.id)
        restored.report.outcomes.removeLast()
        try #require(store.replace(restored))
        #expect(try files(in: f) == before)
        #expect(TrashStamp(path: neighbour.path) == stamp)
        #expect(store.entries().map(\.report.outcomes.count) == [0, 1])
        try #require(store.clearEntries())
        #expect(!store.replace(restored))
        #expect(try files(in: f).isEmpty)
    }

    /// An older build can create another list after migration. Its stale copy must not
    /// undo a restore, and both originals must survive until the user clears the journal.
    @Test func migrationKeepsBothOriginalsAndImportsEachIDOnce() throws {
        let f = try Fixture()
        let folder = URL(fileURLWithPath: f.root)
        let legacy = folder.appendingPathComponent("history.json")
        let first = entry(1)
        var second = entry(2, objects: 1)
        let third = entry(3)
        let original = try legacyData([second, first])
        try original.write(to: legacy)
        let store = HistoryStore(folder: folder)
        #expect(store.entries().map(\.id) == [second.id, first.id])
        #expect(Presence(path: legacy.path) == .absent)
        #expect(try Data(contentsOf: legacy.appendingPathExtension("migrated")) == original)

        var restored = second
        restored.report.outcomes = []
        try #require(store.replace(restored))
        second.report.date.addTimeInterval(10)
        let another = try legacyData([third, second, third])
        try another.write(to: legacy)
        let reopened = HistoryStore(folder: folder)
        let saved = reopened.entries()
        #expect(saved.map(\.id) == [third.id, second.id, first.id])
        #expect(saved.allSatisfy { $0.report.outcomes.isEmpty })
        #expect(try files(in: f).count == 3)
        #expect(Presence(path: legacy.path) == .absent)
        let copies = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("history.json.migrated") }
        let archives = try copies.map { try Data(contentsOf: $0) }
        #expect(archives.count == 2)
        #expect(Set(archives) == [original, another])

        let unrelated = try f.file(f.sys("/history/notes.json"))
        let notes = try f.file(f.sys("/history.json.migrated-notes"))
        try #require(reopened.clearEntries())
        #expect(store.entries().isEmpty)
        #expect(copies.allSatisfy { Presence(path: $0.path) == .absent })
        #expect(Presence(path: unrelated) == .present)
        #expect(Presence(path: notes) == .present)
    }

    /// If archiving fails after the last write, a retry must reuse every file. The old
    /// list order is the only way to distinguish removals made in the same second.
    @Test func retryAfterFailedArchivePreservesFilesAndListOrder() throws {
        let f = try Fixture()
        let folder = URL(fileURLWithPath: f.root)
        let store = HistoryStore(folder: folder)
        let legacy = folder.appendingPathComponent("history.json")
        let records = (0..<3).map { _ in entry(1) }.sorted { $0.id.uuidString < $1.id.uuidString }
        let original = try legacyData(records)
        try original.write(to: legacy)
        try #require(chflags(legacy.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(legacy.path, 0) }
        let next = entry(2)
        #expect(!store.append(next))
        #expect(try Data(contentsOf: legacy) == original)
        let migrated = try files(in: f)
        let stamps = migrated.compactMap { TrashStamp(path: $0.path) }
        try #require(stamps.count == records.count)

        try #require(chflags(legacy.path, 0) == 0)
        try #require(store.append(next))
        #expect(store.entries().map(\.id) == [next.id] + records.map(\.id))
        #expect(try files(in: f).count == 4)
        #expect(migrated.compactMap { TrashStamp(path: $0.path) } == stamps)
        #expect(try Data(contentsOf: legacy.appendingPathExtension("migrated")) == original)
    }

    /// Two builds can finish removals while the first writer is still migrating the list.
    @Test func concurrentWritersMigrateOnceAndKeepEveryAppend() throws {
        let f = try Fixture()
        let folder = URL(fileURLWithPath: f.root)
        let legacy = folder.appendingPathComponent("history.json")
        let first = entry(0)
        let original = try legacyData([first])
        try original.write(to: legacy)
        let records = (1...20).map { entry($0) }
        DispatchQueue.concurrentPerform(iterations: records.count) { index in
            #expect(HistoryStore(folder: folder).append(records[index]))
        }
        let saved = HistoryStore(folder: folder).entries()
        #expect(saved.map(\.id) == records.reversed().map(\.id) + [first.id])
        #expect(try files(in: f).count == 21)
        #expect(try Data(contentsOf: legacy.appendingPathExtension("migrated")) == original)
    }

    /// The old list decoder skips a future status but the migrated copy keeps every byte.
    @Test func firstAppendImportsReadableRecordsAndSetsAsideANonList() throws {
        let f = try Fixture()
        let folder = URL(fileURLWithPath: f.root)
        let store = HistoryStore(folder: folder)
        let legacy = folder.appendingPathComponent("history.json")
        let first = entry(1)
        let third = entry(3)
        let data = try legacyData([entry(2, objects: 1), first])
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "trashed", with: "vaporised")
        try Data(text.utf8).write(to: legacy)
        try #require(store.append(third))
        #expect(store.entries().map(\.id) == [third.id, first.id])
        #expect(try Data(contentsOf: legacy.appendingPathExtension("migrated")) == Data(text.utf8))
        let invalid = Data("{}".utf8)
        try invalid.write(to: legacy)
        #expect(store.entries().map(\.id) == [third.id, first.id])
        #expect(try Data(contentsOf: legacy.appendingPathExtension("unreadable")) == invalid)
    }

    /// An entry written by a future build, an oversized file and a closed file must all
    /// survive replacement attempts and eviction while other reports remain usable.
    @Test func unreadableEntriesSurviveWritesAndEviction() throws {
        let f = try Fixture()
        let folder = URL(fileURLWithPath: f.root)
        let store = HistoryStore(folder: folder)
        let records = (0..<204).map { entry($0, objects: 1) }
        try legacyData(Array(records.prefix(200))).write(to: folder.appendingPathComponent("history.json"))
        try #require(store.entries().count == 200)
        let oldest = Array(try files(in: f).reversed().prefix(4))
        try #require(oldest.count == 4)
        let text = try String(contentsOf: oldest[0], encoding: .utf8)
        let unknown = text.replacingOccurrences(of: "trashed", with: "vaporised")
        try unknown.write(to: oldest[0], atomically: true, encoding: .utf8)
        let size: off_t = 64 * 1024 * 1024 + 1
        try #require(truncate(oldest[1].path, size) == 0)
        let closed = oldest[2]
        let original = try Data(contentsOf: closed)
        let broken = Data("{".utf8)
        try broken.write(to: oldest[3])
        try #require(chmod(closed.path, 0) == 0)
        defer { chmod(closed.path, 0o600) }

        #expect(store.entries().map(\.id) == records[4..<200].reversed().map(\.id))
        for record in records.prefix(4) {
            #expect(!store.replace(record))
            #expect(!store.append(record))
        }
        for record in records.suffix(4) {
            try #require(store.append(record))
        }
        #expect(store.entries().map(\.id) == records.dropFirst(4).reversed().map(\.id))
        #expect(try String(contentsOf: oldest[0], encoding: .utf8) == unknown)
        var info = stat()
        try #require(lstat(oldest[1].path, &info) == 0)
        #expect(info.st_size == size)
        try #require(chmod(closed.path, 0o600) == 0)
        #expect(try Data(contentsOf: closed) == original)
        #expect(try Data(contentsOf: oldest[3]) == broken)
    }

    /// A link must not redirect a read, a replacement or a clear to a different directory.
    @Test func journalLinksCannotRedirectDiskAccess() throws {
        let f = try Fixture()
        let folder = URL(fileURLWithPath: f.root)
        let store = HistoryStore(folder: folder)
        let record = entry(1)
        let manager = FileManager.default
        let legacy = folder.appendingPathComponent("history.json")
        let source = folder.appendingPathComponent("old")
        try legacyData([record]).write(to: source)
        try manager.createSymbolicLink(at: legacy, withDestinationURL: source)
        #expect(!store.append(record))
        #expect(store.entries().isEmpty)
        try manager.removeItem(at: legacy)

        try #require(store.append(record))
        let file = try #require(files(in: f).first)
        let target = folder.appendingPathComponent("saved")
        try manager.moveItem(at: file, to: target)
        try manager.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(store.entries().isEmpty)
        #expect(!store.replace(record))
        #expect(!store.append(record))
        #expect(try manager.destinationOfSymbolicLink(atPath: file.path) == target.path)
        try manager.removeItem(at: file)
        try manager.moveItem(at: target, to: file)
        let directory = folder.appendingPathComponent("history")
        let moved = folder.appendingPathComponent("moved")
        try manager.moveItem(at: directory, to: moved)
        try manager.createSymbolicLink(at: directory, withDestinationURL: moved)
        #expect(!store.clearEntries())
        #expect(!store.append(entry(2)))
        #expect(!store.replace(record))
        #expect(store.entries().isEmpty)
        #expect(try manager.contentsOfDirectory(atPath: moved.path) == [file.lastPathComponent])
    }

    #if !DEBUG
    /// Start each run with the same full journal. Keep setup and any first access migration
    /// outside the timed operations so that an append always has to evict one record.
    @Test func fullJournalPerformance() throws {
        let records = (0..<200).reversed().map { entry($0, objects: 500) }
        let seed = try legacyData(records)
        let next = entry(200, objects: 500)
        var restored = records[100]
        restored.report.outcomes.removeLast()
        let clock = ContinuousClock()

        for run in 1...3 {
            let f = try Fixture()
            let folder = URL(fileURLWithPath: f.root)
            let legacy = folder.appendingPathComponent("history.json")
            try seed.write(to: legacy, options: .atomic)
            let store = HistoryStore(folder: folder)
            var count = 0
            let firstRead = clock.measure { count = store.entries().count }
            try #require(count == 200)

            let files = if Presence(path: legacy.path) == .present {
                [legacy]
            } else {
                try FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("history"),
                                                            includingPropertiesForKeys: nil)
            }
            var bytes: Int64 = 0
            var allocated: Int64 = 0
            for file in files {
                var info = stat()
                try #require(lstat(file.path, &info) == 0)
                bytes += info.st_size
                allocated += info.st_blocks * 512
            }
            var archive = stat()
            if files.count > 1 {
                try #require(lstat(legacy.appendingPathExtension("migrated").path, &archive) == 0)
            }

            var loaded: [HistoryEntry] = []
            var appended = false
            var replaced = false
            let read = clock.measure { loaded = store.entries() }
            let append = clock.measure { appended = store.append(next) }
            let replace = clock.measure { replaced = store.replace(restored) }
            try #require(loaded.map(\.id) == records.map(\.id))
            try #require(appended && replaced)
            let saved = store.entries()
            #expect(saved.count == 200)
            #expect(saved.first?.id == next.id)
            #expect(saved.first { $0.id == restored.id }?.report.outcomes.count == 499)
            print("AUDIT run=\(run) files=\(files.count) bytes=\(bytes) allocated=\(allocated) "
                  + "archive_bytes=\(archive.st_size) archive_allocated=\(archive.st_blocks * 512) "
                  + "first_read_ms=\(firstRead / .milliseconds(1)) "
                  + "entries_ms=\(read / .milliseconds(1)) append_ms=\(append / .milliseconds(1)) "
                  + "replace_ms=\(replace / .milliseconds(1))")
            withExtendedLifetime(f) {}
        }
    }
    #endif
}
