import Foundation
import Testing
@testable import UprootCore

#if !DEBUG
/// Run these measurements in isolation with the release build and testing enabled.
@Suite(.serialized) struct MatchingSpeedTests {
    /// Warm up lazy tables and reuse the same scratch buffer as a walker thread would.
    @Test func measuresNameMatching() throws {
        let f = try Fixture()
        let query = SearchQuery(products: ["Terrain"])
        let layout = ScanLayout(environment: f.environment, options: query.options)
        let collector = HitCollector(terms: query.termSet(), layout: layout,
                                     placement: PlacementResolver(environment: f.environment),
                                     options: query.options, excludes: [])
        let parent = WalkDirectory(path: f.user("Library/Application Support/Acme Audio"), remainingDepth: .max)
        var scratch = [UInt8]()
        scratch.reserveCapacity(256)
        let report = "Отчёт за 2024 год финал.docx"
        for (label, name, type) in [("ASCII", "Report for 2024 final.docx", EntryType.file),
                                    ("Cyrillic", report, .file),
                                    ("Latin", "Résumé de décembre 2024.docx", .file),
                                    ("directory", "Other 2024", .directory),
                                    ("skipped", "node_modules", .directory)] {
            Array(name.utf8).withUnsafeBufferPointer { bytes in
                measure(label) {
                    let child = collector.visit(parent: parent, name: bytes, type: type, scratch: &scratch)
                    return child?.path.utf8.count ?? scratch.count
                }
            }
        }
        #expect(collector.hitCount == 0)
        measure("Cyrillic fold") { NameFolding.fold(report).bytes.count }
    }

    private func measure(_ label: String, operation: () -> Int) {
        let iterations = 100_000
        var total = operation()
        var samples = [Double]()
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations { total += operation() }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            samples.append(Double(elapsed) / Double(iterations) / 1_000)
        }
        print("AUDIT \(label) µs/name \(samples), median \(samples.sorted()[1]), checksum \(total)")
    }

    /// Time the whole scan separately from creating and removing the fixture.
    @Test func measuresScanOfEightThousandFolders() async throws {
        let f = try Fixture()
        let root = f.user("Library/Application Support/Acme Audio")
        for index in 0..<4_000 {
            try f.directory(root + "/Reverb \(index)")
            try f.directory(root + "/Other \(index)")
        }
        var samples = [Double]()
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = await f.scan(["Reverb"])
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            samples.append(Double(elapsed) / 1_000_000)
            #expect(result.items.count == 4_000)
        }
        print("AUDIT Reverb scan ms \(samples), median \(samples.sorted()[1])")
    }
}
#endif
