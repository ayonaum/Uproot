import Foundation
import Testing
@testable import UprootCore

/// How long the remover takes over a long list, for the audit's before and after. The numbers
/// are printed with the prefix "AUDIT" and only mean something in a release build:
/// `swift test -c release -Xswiftc -enable-testing --filter RemovalSpeedTests`.
///
/// The tests check only that everything went. A limit on the time itself would fail on a busy
/// machine for reasons that have nothing to do with the remover.
@Suite(.serialized) struct RemovalSpeedTests {
    private static let itemCount = 1000
    private static let runs = 3

    /// A long list from one folder, such as a cache of a thousand files.
    @Test func aThousandFilesFromOneFolder() async throws {
        try await measure("1000 files in 1 folder", folders: 1, settle: .milliseconds(10))
        try await measure("1000 files in 1 folder, no pause before the check", folders: 1, settle: .zero)
    }

    /// The same number spread over many folders, the way an uninstall finds them.
    @Test func aThousandFilesFromFiftyFolders() async throws {
        try await measure("1000 files in 50 folders", folders: 50, settle: .milliseconds(10))
        try await measure("1000 files in 50 folders, no pause before the check", folders: 50, settle: .zero)
    }

    /// `settle` is the pause before the remover looks for what came back. It is the same fixed wait
    /// before and after any change to the remover, so it is measured both with and without.
    private func measure(_ label: String, folders: Int, settle: Duration) async throws {
        var durations: [Duration] = []
        for _ in 0..<Self.runs {
            let f = try Fixture()
            var items: [FoundItem] = []
            for index in 0..<Self.itemCount {
                // Names without a trailing counter, so that none of them could become another's
                // name in the Trash and every one may go at the same time as the others.
                let path = try f.file(f.user("Library/Application Support/Vendor/Part-\(index % folders)/item-\(index).bin"))
                items.append(FoundItem(id: path, kind: .file, path: path, name: (path as NSString).lastPathComponent,
                                       category: .other, relevance: .high, reasons: [], locationTitle: "", size: 1))
            }
            let remover = Remover(environment: f.environment, elevator: nil, settleDelay: settle)
            let clock = ContinuousClock()
            let start = clock.now
            let report = await remover.remove(items, mode: .permanent)
            durations.append(clock.now - start)

            #expect(report.outcomes.count == Self.itemCount)
            #expect(report.outcomes.allSatisfy { $0.status == .deleted })
            #expect(items.allSatisfy { !Remover.exists($0.path) })
        }
        let sorted = durations.sorted()
        let all = sorted.map { Self.milliseconds($0) }.joined(separator: ", ")
        print("AUDIT removal \(label): median \(Self.milliseconds(sorted[sorted.count / 2])) ms (runs: \(all))")
    }

    private static func milliseconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.1f", Double(seconds) * 1000 + Double(attoseconds) / 1e15)
    }
}
