import Foundation
import Testing
@testable import UprootCore

/// The parts of a scan around the walk: timings, volumes, sources read on the side, the quick
/// look after a removal.
@Suite struct ScanPipelineTests {
    private func terrainFixture() throws -> Fixture {
        let f = try Fixture()
        try f.bundle(f.sys("/Applications/Terrain.app"), identifier: "com.wavescrate.terrain")
        try f.bundle(f.sys("/Applications/Terrain FX.app"), identifier: "com.wavescrate.terrainfx")
        try f.bundle(f.sys("/Library/Audio/Plug-Ins/VST3/Terrain.vst3"), identifier: "com.wavescrate.terrain.vst3")
        try f.file(f.sys("/Library/Application Support/Waves Crate/Terrain/Content/a.bin"))
        try f.file(f.sys("/Library/Application Support/Waves Crate/Terrain FX/Content/b.bin"))
        try f.file(f.user("Library/WavesCrate/Terrain/Banks/5AM.terrain"))
        try f.file(f.user("Library/WavesCrate/Terrain FX/InstrumentSettings.json"))
        try f.file(f.user("Library/Caches/Terrain/cache.db"))
        try f.file(f.user("Library/Preferences/com.wavescrate.terrain.plist"))
        try f.file(f.user("Library/Saved Application State/com.wavescrate.terrain.savedState/data.data"))
        try f.file(f.user("Library/Noizefield/Terrain/preset.fxp"))
        try f.file(f.user("Documents/school/terrain analysis.docx"))
        try f.receipt("com.wavescrate.terrain.pkg", payload: ["Library/Audio/Plug-Ins/VST3/Terrain.vst3"])
        return f
    }

    /// What makes two results the same list for the user: the same rows, judged, nested and
    /// counted the same way.
    private struct Row: Hashable {
        var id: String
        var relevance: Relevance
        var parentID: String?
        var unrelated: Int
        var reasons: [String]

        init(_ item: FoundItem) {
            id = item.id
            relevance = item.relevance
            parentID = item.parentID
            unrelated = item.unrelatedChildCount
            reasons = item.reasons.map { String(describing: $0) }.sorted()
        }
    }

    @Test func everyPartOfTheScanIsTimed() async throws {
        let f = try terrainFixture()
        let result = await f.scan(["Terrain"], vendors: ["Waves Crate"])
        let steps = Set(result.timings.map(\.step))
        for step in [ScanStep.volumes, .walk, .sources, .identifiers, .receipts, .payloads, .assembly, .launchJobs,
                     .links, .volumeItems, .finishing] {
            #expect(steps.contains(step), "\(step)")
        }
        // A fixture has no processes of its own, so there is nothing to time for them.
        #expect(!steps.contains(.processes))
        #expect(result.timings.allSatisfy { $0.seconds >= 0 && $0.seconds <= result.duration + 0.01 })

        let files = await f.scan(["Terrain"], target: .files)
        #expect(files.timings.map(\.step) == [.volumes, .walk, .finishing])
    }

    /// A disk that stops answering blocks any call that reaches it, where cancelling cannot help.
    /// The scan must not wait for it with the user.
    @Test func aVolumeThatDoesNotAnswerIsLeftOut() async throws {
        let f = try Fixture()
        try f.file(f.sys("/Volumes/Terrain Installer/Terrain.pkg"))
        try f.bundle(f.sys("/Volumes/Backup/Terrain.vst3"))
        let silent = f.sys("/Volumes/Backup")
        var tuning = ScanTuning()
        tuning.volumeTimeout = .milliseconds(300)
        tuning.describeVolume = { mountPoint, environment in
            if mountPoint == silent { Thread.sleep(forTimeInterval: 3) }
            return Volumes.describe(mountPoint: mountPoint, environment: environment)
        }
        let scanner = Scanner(environment: f.environment, appleSignature: { _, _ in false }, tuning: tuning)

        let clock = ContinuousClock()
        let began = clock.now
        let result = await scanner.scan(SearchQuery(products: ["Terrain"], options: ScanOptions(includeExternalVolumes: true)))
        #expect(clock.now - began < .seconds(2))

        #expect(result.unresponsiveVolumes == [silent])
        #expect(result.item(f.sys("/Volumes/Terrain Installer"))?.relevance == .high)
        // Neither offered for ejecting nor walked: nothing from it is in the list.
        #expect(!result.items.contains { $0.path.hasPrefix(silent) })
    }

    /// After a removal the app looks again. Walking the whole disk a second time doubles the time
    /// a removal takes; reading the folders that held the removed items must find the same.
    @Test func aRecheckAfterRemovalFindsWhatAFullScanFinds() async throws {
        let f = try terrainFixture()
        let first = await f.scan(["Terrain"], vendors: ["Waves Crate"])
        let removed = [
            f.sys("/Applications/Terrain.app"),
            f.user("Library/WavesCrate"),
            f.user("Library/Caches/Terrain"),
            f.user("Library/Preferences/com.wavescrate.terrain.plist"),
        ].compactMap { first.item($0) }
        #expect(removed.count == 4)
        let report = await Remover(environment: f.environment, elevator: nil, settleDelay: .milliseconds(10))
            .remove(removed, mode: .permanent)
        #expect(report.problems.isEmpty)

        // A program still running puts some of it back, under the old name and under a new one.
        try f.file(f.user("Library/Caches/Terrain/cache.db"))
        try f.file(f.user("Library/Preferences/com.wavescrate.terrain.backup.plist"))

        let scanner = Scanner(environment: f.environment, appleSignature: { _, _ in false })
        let recheck = await scanner.recheck(first, removed: removed)
        let full = await f.scan(["Terrain"], vendors: ["Waves Crate"])

        #expect(recheck.isRecheck)
        #expect(!full.isRecheck)
        #expect(Set(recheck.items.map(Row.init)) == Set(full.items.map(Row.init)))
        #expect(recheck.item(f.user("Library/Caches/Terrain"))?.relevance == .high)
        #expect(recheck.item(f.user("Library/Preferences/com.wavescrate.terrain.backup.plist")) != nil)
        #expect(recheck.item(f.sys("/Applications/Terrain.app")) == nil)
        #expect(recheck.entriesScanned < full.entriesScanned)

        // A second recheck can start from the first.
        let again = await scanner.recheck(recheck, removed: [])
        #expect(Set(again.items.map(Row.init)) == Set(full.items.map(Row.init)))
    }

    /// A folder inside a matched product is never read by the full walk; a recheck must not read it either.
    @Test func aRecheckReadsOnlyFoldersTheWalkWouldRead() async throws {
        let f = try terrainFixture()
        try f.file(f.sys("/Applications/Terrain.app/Contents/Resources/Terrain Help.txt"))
        let first = await f.scan(["Terrain"], vendors: ["Waves Crate"])
        let inside = FoundItem(id: f.sys("/Applications/Terrain.app/Contents/Resources/Terrain Help.txt"), kind: .file,
                               path: f.sys("/Applications/Terrain.app/Contents/Resources/Terrain Help.txt"),
                               name: "Terrain Help.txt", category: .applications, relevance: .high, reasons: [],
                               locationTitle: "")
        let recheck = await Scanner(environment: f.environment, appleSignature: { _, _ in false })
            .recheck(first, removed: [inside])
        #expect(!recheck.items.contains { $0.path.hasPrefix(f.sys("/Applications/Terrain.app/")) })
        #expect(recheck.entriesScanned == 0)
    }

    @Test func aPayloadThatCannotBeReadIsUnknownRatherThanEmpty() throws {
        let f = try Fixture()
        try f.plist(f.sys("/private/var/db/receipts/dev.example.broken.pkg.plist"),
                    ["PackageIdentifier": "dev.example.broken.pkg", "InstallPrefixPath": "/"])
        try f.file(f.sys("/private/var/db/receipts/dev.example.broken.pkg.bom"), "not a bill of materials")
        try f.plist(f.sys("/private/var/db/receipts/dev.example.gone.pkg.plist"),
                    ["PackageIdentifier": "dev.example.gone.pkg", "InstallPrefixPath": "/"])
        let receipts = Receipts(environment: f.environment, placement: PlacementResolver(environment: f.environment))

        #expect(receipts.readPayload(of: receipts.record(for: "dev.example.broken.pkg")) == nil)
        #expect(receipts.readPayload(of: receipts.record(for: "dev.example.gone.pkg")) == [])
        #expect(receipts.packageIDs() == ["dev.example.broken.pkg", "dev.example.gone.pkg"])
    }

    @Test func aListingTellsMissingFromForbidden() throws {
        let f = try Fixture()
        try f.file(f.user("Closed/inside.txt"))
        let closed = f.user("Closed")
        chmod(closed, 0o000)
        defer { chmod(closed, 0o755) }

        var codes: [Int32] = []
        #expect(Listing.names(atPath: f.user("Missing")) { _, code in codes.append(code) } == [])
        #expect(Listing.names(atPath: closed) { _, code in codes.append(code) } == nil)
        #expect(codes == [EACCES])
        #expect(Set(Listing.names(atPath: f.home) ?? []) == ["Library", "Closed"])
    }

    /// A file search for "log" can match hundreds of thousands of names. The walk stops at the
    /// limit, and the result says so instead of passing for complete.
    @Test func theWalkStopsAtTheMatchLimit() async throws {
        let f = try Fixture()
        for index in 0..<40 { try f.file(f.user("Documents/Reverb \(index).txt")) }
        var tuning = ScanTuning()
        tuning.hitLimit = 10
        let scanner = Scanner(environment: f.environment, appleSignature: { _, _ in false }, tuning: tuning)

        let limited = await scanner.scan(SearchQuery(target: .files, products: ["Reverb"]))
        #expect(limited.items.count == 10)
        #expect(limited.reachedHitLimit)
        #expect(!limited.wasCancelled)

        let all = await f.scan(["Reverb"], target: .files)
        #expect(all.items.count == 40)
        #expect(!all.reachedHitLimit)
    }

    /// The walk and the identifier lookup read the same Library folders; one that neither may
    /// read is still one folder the user is told about.
    @Test func aFolderNoStepCanReadCountsOnce() async throws {
        let f = try Fixture()
        try f.bundle(f.sys("/Applications/Gadget.app"), identifier: "dev.example.gadget")
        let preferences = f.user("Library/Preferences")
        try f.file(preferences + "/dev.example.gadget.plist")
        chmod(preferences, 0o000)
        defer { chmod(preferences, 0o755) }

        let result = await f.scan(["Gadget"])
        #expect(result.identifiers == ["dev.example.gadget"])
        #expect(result.unreadableSample.filter { $0 == preferences }.count == 1)
    }

    /// A second search in the same session reads only the folders that changed. Whatever
    /// changed, whether added, removed, renamed or closed, must be seen as it is now.
    @Test func foldersAreReadAgainOnlyWhenTheyChanged() async throws {
        let f = try terrainFixture()
        let cache = DirectoryCache(settling: 0)
        let cached = Scanner(environment: f.environment, appleSignature: { _, _ in false }, directoryCache: cache)
        let plain = Scanner(environment: f.environment, appleSignature: { _, _ in false })
        let query = SearchQuery(products: ["Terrain"], vendors: ["Waves Crate"])

        let first = await cached.scan(query)
        #expect(cache.folderCount > 10)
        #expect(cache.hitCount == 0)
        let second = await cached.scan(query)
        #expect(cache.hitCount > 10)
        #expect(Set(second.items.map(Row.init)) == Set(first.items.map(Row.init)))
        #expect(second.entriesScanned == first.entriesScanned)

        // Added, removed, renamed and closed after the folders were cached.
        try f.file(f.user("Library/Caches/Terrain Cloud/blob"))
        try FileManager.default.removeItem(atPath: f.user("Library/Noizefield/Terrain"))
        try FileManager.default.moveItem(atPath: f.sys("/Library/Application Support/Waves Crate/Terrain FX"),
                                         toPath: f.sys("/Library/Application Support/Waves Crate/Terrain Echo"))
        let closed = f.user("Library/Saved Application State")
        chmod(closed, 0o000)
        defer { chmod(closed, 0o755) }

        let afterChanges = await cached.scan(query)
        let fresh = await plain.scan(query)
        #expect(Set(afterChanges.items.map(Row.init)) == Set(fresh.items.map(Row.init)))
        #expect(afterChanges.item(f.user("Library/Caches/Terrain Cloud")) != nil)
        #expect(afterChanges.item(f.user("Library/Noizefield/Terrain")) == nil)
        #expect(afterChanges.item(f.sys("/Library/Application Support/Waves Crate/Terrain Echo")) != nil)
        #expect(afterChanges.unreadableSample.contains(closed))
        #expect(afterChanges.unreadableCount == fresh.unreadableCount)

        cache.removeAll()
        #expect(cache.folderCount == 0)
    }

    /// Past its limit the cache takes no more folders, and a scan still finds everything.
    @Test func aFullCacheStillLetsTheScanFindEverything() async throws {
        let f = try terrainFixture()
        let cache = DirectoryCache(limit: 2_000, settling: 0)
        let scanner = Scanner(environment: f.environment, appleSignature: { _, _ in false }, directoryCache: cache)
        let query = SearchQuery(products: ["Terrain"], vendors: ["Waves Crate"])
        let first = await scanner.scan(query)
        let second = await scanner.scan(query)
        #expect(cache.folderCount > 0)
        #expect(Set(second.items.map(Row.init)) == Set(first.items.map(Row.init)))
    }

    /// A walk stopped at the match limit did not see everything; a quick look built on it would
    /// pass a part for the whole.
    @Test func aRecheckAfterTheMatchLimitSearchesEverything() async throws {
        let f = try Fixture()
        for index in 0..<40 { try f.file(f.user("Documents/Reverb \(index).txt")) }
        var tuning = ScanTuning()
        tuning.hitLimit = 10
        let scanner = Scanner(environment: f.environment, appleSignature: { _, _ in false }, tuning: tuning)
        let limited = await scanner.scan(SearchQuery(target: .files, products: ["Reverb"]))
        #expect(limited.reachedHitLimit)
        let again = await scanner.recheck(limited, removed: Array(limited.items.prefix(1)))
        #expect(!again.isRecheck)
        #expect(again.reachedHitLimit)
    }

    /// The full walk does not follow a link that took a folder's place; the quick look must not either.
    @Test func aRecheckDoesNotFollowAFolderReplacedByALink() async throws {
        let f = try terrainFixture()
        let first = await f.scan(["Terrain"], vendors: ["Waves Crate"])
        let removed = try #require(first.item(f.user("Library/Caches/Terrain")))
        _ = await Remover(environment: f.environment, elevator: nil, settleDelay: .milliseconds(10))
            .remove([removed], mode: .permanent)
        let caches = f.user("Library/Caches")
        // Somewhere no walk of this disk reaches.
        let elsewhere = NSTemporaryDirectory() + "uproot-elsewhere-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: elsewhere) }
        try f.file(elsewhere + "/Terrain Elsewhere/data")
        try FileManager.default.moveItem(atPath: caches, toPath: f.user("Caches before"))
        try FileManager.default.createSymbolicLink(atPath: caches, withDestinationPath: elsewhere)

        let recheck = await Scanner(environment: f.environment, appleSignature: { _, _ in false })
            .recheck(first, removed: [removed])
        let full = await f.scan(["Terrain"], vendors: ["Waves Crate"])
        #expect(recheck.item(caches + "/Terrain Elsewhere") == nil)
        #expect(Set(recheck.items.map(Row.init)) == Set(full.items.map(Row.init)))
    }

    /// A folder that changed a moment ago may change again within the same tick of a coarse
    /// clock (HFS+, exFAT); such a folder is not kept.
    @Test func aFolderThatJustChangedIsNotKept() async throws {
        let f = try terrainFixture()
        let cache = DirectoryCache(settling: 3_600)
        _ = await Scanner(environment: f.environment, appleSignature: { _, _ in false }, directoryCache: cache)
            .scan(SearchQuery(products: ["Terrain"]))
        #expect(cache.folderCount == 0)
    }

    /// Storing a folder again replaces its listing and its share of the limit; one that no longer
    /// fits gives its old share back.
    @Test func theCacheCountsEachFolderOnce() throws {
        let cache = DirectoryCache(limit: 1_000, settling: 0)
        var info = stat()
        info.st_ino = 7
        var listing = DirectoryCache.Listing(info)
        let name = Array("Terrain".utf8)
        name.withUnsafeBufferPointer { listing.append(name: $0, type: .file, inode: 8) }
        cache.store(listing, for: "/a/b")
        let once = cache.storedBytes
        cache.store(listing, for: "/a/b")
        #expect(cache.storedBytes == once)
        #expect(cache.listing(for: "/a/b", matching: info) != nil)

        var big = DirectoryCache.Listing(info)
        let long = [UInt8](repeating: 0x61, count: 2_000)
        long.withUnsafeBufferPointer { big.append(name: $0, type: .file, inode: 9) }
        cache.store(big, for: "/a/b")
        #expect(cache.folderCount == 0)
        #expect(cache.storedBytes == 0)
    }
}
