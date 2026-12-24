import Foundation
import os
import Testing
@testable import UprootCore

/// Exercises the order and nesting of results independently of the order of directory entries.
@Suite(.serialized) struct AssemblySpeedTests {
    /// Simultaneous requests must also share one attempt when the first read fails.
    @Test func concurrentLookupsReadEachBundleOnce() throws {
        let f = try Fixture()
        let product = try f.bundle(f.sys("/Applications/Widget.app"), identifier: "dev.acme.widget")
        let missing = try f.bundle(f.sys("/Applications/Missing.app"))
        let reads = OSAllocatedUnfairLock(initialState: [String: Int]())
        let cache = BundleInfoCache()
        DispatchQueue.concurrentPerform(iterations: 32) { index in
            let path = index.isMultiple(of: 2) ? product : missing
            _ = cache.info(atPath: path) {
                reads.withLock { $0[path, default: 0] += 1 }
                return BundleInspector.info(atPath: path)
            }
        }
        #expect(reads.withLock { $0 } == [product: 1, missing: 1])
    }

    /// Neither a changed plist nor a newly readable one should change the evidence midway through a scan.
    @Test func allStagesShareBundleReadsIncludingMissingPlists() throws {
        let f = try Fixture()
        let product = try f.bundle(f.sys("/Applications/Widget.app"), identifier: "dev.acme.widget")
        let apple = try f.bundle(f.sys("/Applications/Keynote.app"), identifier: "com.apple.Keynote")
        let missing = try f.bundle(f.sys("/Applications/Absent.app"))
        let query = SearchQuery(products: ["Widget", "Keynote", "Absent"])
        let resolver = PlacementResolver(environment: f.environment)
        let hits = f.collectHits(query, resolver: resolver)
        let cache = BundleInfoCache()
        let terms = query.termSet()
        let found = BundleInspector.identifiers(of: Array(hits.values), resolver: resolver, products: terms.products,
                                                cache: cache)
        #expect(found.map(\.identifier) == ["dev.acme.widget"])

        for path in [product, apple, missing] {
            try f.plist(path + "/Contents/Info.plist", ["CFBundleIdentifier": "com.apple.Changed"])
        }
        let removable = BundleInspector.removableAppleIdentifiers(of: Array(hits.values), environment: f.environment,
                                                                  isSignedByApple: f.signedByApple(apple), cache: cache)
        #expect(removable == ["com.apple.keynote"])
        var assembler = Assembler(environment: f.environment, resolver: resolver, terms: terms,
                                  removableAppleIdentifiers: removable, bundleInfo: cache)
        assembler.add(hits: hits)
        let items = assembler.finish()
        #expect(items.first { $0.path == product }?.detail == .bundle(identifier: "dev.acme.widget", version: "1.0.0"))
        #expect(items.first { $0.path == apple }?.detail == .bundle(identifier: "com.apple.Keynote", version: "1.0.0"))
        #expect(items.first { $0.path == missing }?.detail == ItemDetail.none)
        #expect(BundleInspector.info(atPath: missing)?.identifier == "com.apple.Changed")
    }

    /// Only actual path components count, even when a sibling starts with the entire name.
    @Test func ancestorsRequireWholeComponentsAndLateOwnersHideChildren() throws {
        let f = try Fixture()
        let owner = f.user("Library/Application Support/Мастер")
        let child = try f.file(owner + "/Deep/Child")
        let sibling = try f.file(owner + " Plus/Deep/Child")
        let terms = SearchQuery(products: ["Мастер"]).termSet()
        var assembler = Assembler(environment: f.environment, resolver: PlacementResolver(environment: f.environment),
                                  terms: terms)
        assembler.add(hit: RawHit(path: child, type: .file, isBundle: false, evaluation: NameEvaluation()))
        assembler.add(hit: RawHit(path: sibling, type: .file, isBundle: false, evaluation: NameEvaluation()))
        assembler.add(hit: RawHit(path: owner, type: .directory, isBundle: false,
                                  evaluation: terms.evaluate(NameFolding.fold("Мастер"))))
        #expect(assembler.trustedItem(containing: child)?.id == owner)
        #expect(assembler.trustedItem(containing: sibling) == nil)
        #expect(Set(assembler.finish().map(\.path)) == [owner, sibling])
    }

    /// A mixed subfolder contains a match, but a link to an empty folder is still unrelated.
    @Test func coverageCountsOnlyChildrenWithoutMatches() async throws {
        let f = try Fixture()
        let vendor = f.user("Library/Application Support/Acme Audio")
        try f.file(vendor + "/Mixed/Reverb")
        try f.file(vendor + "/Mixed/Personal")
        try f.file(vendor + "/Mixed Extra/Other")
        try f.directory(vendor + "/Empty")
        try FileManager.default.createSymbolicLink(atPath: vendor + "/Alias", withDestinationPath: vendor + "/Empty")
        let result = await f.scan(["Reverb"], vendors: ["Acme Audio"])
        let folder = try #require(result.item(vendor))
        #expect(folder.relevance == .medium)
        #expect(folder.unrelatedChildCount == 2)
        #expect(result.item(vendor + "/Mixed/Reverb")?.parentID == vendor)
    }

    @Test func categoryAndRelevancePrecedeNaturalPathOrder() throws {
        let f = try Fixture()
        var application = f.sortItem("Last")
        application.category = .applications
        application.relevance = .low
        var high = f.sortItem("Widget")
        high.relevance = .high
        let names = ["Part 10", "Part 2b", "Part 02", "Part 2", "Part 1", "part 2b"]
        let expected = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let ordered = Assembler.sorted(names.map { f.sortItem($0) } + [high, application])
        #expect(ordered.map(\.name) == ["Last", "Widget"] + expected)
    }

    @Test func numbersSortNaturallyAndCaseVariantsStayTogether() throws {
        let f = try Fixture()
        let names = ["Файл 10", "c", "B", "a", "Файл 2", "b"]
        var assembler = Assembler(environment: f.environment, resolver: PlacementResolver(environment: f.environment),
                                  terms: SearchQuery(products: ["File"]).termSet(), fileSearch: true)
        assembler.add(items: names.map { f.sortItem($0) })
        let ordered = assembler.finish().map(\.name)
        let two = try #require(ordered.firstIndex(of: "Файл 2"))
        let ten = try #require(ordered.firstIndex(of: "Файл 10"))
        let lower = try #require(ordered.firstIndex(of: "b"))
        let upper = try #require(ordered.firstIndex(of: "B"))
        #expect(two < ten)
        #expect(abs(lower - upper) == 1)
    }

    #if !DEBUG
    /// Unrelated files and containers without products used to trigger a full search of the results each.
    @Test func containersCountUnrelatedChildren() throws {
        let f = try Fixture()
        let query = SearchQuery(products: ["Reverb"], vendors: ["Acme Audio"])
        let resolver = PlacementResolver(environment: f.environment)
        for index in 0..<500 {
            let folder = f.user("Library/Application Support/Acme Audio \(index)")
            for other in 0..<4 { try f.file(folder + "/Other \(other)") }
            if index.isMultiple(of: 2) { try f.file(folder + "/Reverb") }
        }
        let hits = f.collectHits(query, resolver: resolver)
        #expect(hits.count == 750)
        let clock = ContinuousClock()
        for run in 1...3 {
            var assembler = Assembler(environment: f.environment, resolver: resolver, terms: query.termSet())
            assembler.add(hits: hits)
            let start = clock.now
            let items = assembler.finish()
            print("AUDIT containers \(run) finish \(start.duration(to: clock.now))")
            #expect(items.filter { $0.unrelatedChildCount == 4 }.count == 500)
        }
    }

    /// The same hits feed all three runs, so the assembly times exclude the walk.
    @Test func assembleFourThousandProducts() async throws {
        let f = try Fixture()
        let vendor = f.user("Library/Application Support/Acme Audio")
        for index in 1...4_000 {
            try f.directory(vendor + "/Reverb \(index)")
            try f.directory(vendor + "/Other \(index)")
        }

        for query in [SearchQuery(products: ["Reverb"]),
                      SearchQuery(products: ["Reverb"], vendors: ["Acme Audio"]),
                      SearchQuery(target: .files, products: ["Reverb"])] {
            let resolver = PlacementResolver(environment: f.environment)
            let hits = f.collectHits(query, resolver: resolver)
            let mode = query.vendors.isEmpty ? query.target.rawValue : "vendor"
            #expect(hits.count == (query.vendors.isEmpty ? 4_000 : 4_001))
            let clock = ContinuousClock()
            for run in 1...3 {
                let start = clock.now
                let result = await f.scan(query.products, vendors: query.vendors, target: query.target)
                let scan = start.duration(to: clock.now)
                let beforeAdd = clock.now
                var assembler = Assembler(environment: f.environment, resolver: resolver, terms: query.termSet(),
                                          fileSearch: query.target == .files)
                assembler.add(hits: hits)
                let beforeFinish = clock.now
                let items = assembler.finish()
                let end = clock.now
                print("AUDIT \(mode) \(run) scan \(scan) assembly \(beforeAdd.duration(to: end))" +
                      " add \(beforeAdd.duration(to: beforeFinish)) finish \(beforeFinish.duration(to: end))")
                #expect(items == result.items)
            }
        }
    }

    /// The permutation keeps the comparison work reproducible and includes numeric runs of different widths.
    @Test func sortFiftyThousandPaths() throws {
        let f = try Fixture()
        let items = (0..<50_000).map { f.sortItem("Reverb \(($0 * 7919) % 50_000)") }
        for run in 1...3 {
            let clock = ContinuousClock()
            let start = clock.now
            let ordered = Assembler.sorted(items)
            print("AUDIT sort \(run) \(start.duration(to: clock.now))")
            #expect(ordered.enumerated().allSatisfy { $0.element.name == "Reverb \($0.offset)" })
        }
    }
    #endif
}

extension Fixture {
    fileprivate func sortItem(_ name: String) -> FoundItem {
        let path = user("Library/Application Support/Acme Audio/" + name)
        return FoundItem(id: path, kind: .file, path: path, name: name, category: .appData, relevance: .medium,
                         reasons: [], locationTitle: "Acme Audio")
    }

    /// Uses the scanner's walk and match rules without assembling the results.
    fileprivate func collectHits(_ query: SearchQuery, resolver: PlacementResolver) -> [String: RawHit] {
        let layout = ScanLayout(environment: environment, options: query.options, externalVolumes: [])
        let collector = HitCollector(terms: query.termSet(), layout: layout, placement: resolver, options: query.options,
                                     excludes: query.excludes, listsInsideMatches: query.target == .files)
        ParallelWalker(visit: collector.visit, onUnreadable: collector.noteUnreadable).run(roots: layout.roots)
        return collector.hits
    }
}
