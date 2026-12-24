import Foundation
import Testing
@testable import UprootCore

/// Checks how the app interprets launch arguments, typed search terms and counts.
@Suite struct AppLogicTests {
    // MARK: Launch arguments

    @Test func aProgramSearchKeepsBothProductNamesInOrder() {
        let launch = LaunchArguments(arguments: ["--name", "Terrain", "--name", "Terrain FX",
                                                 "--vendor", "Waves Crate", "--scan"])
        #expect(launch.target == .program)
        #expect(launch.products == ["Terrain", "Terrain FX"])
        #expect(launch.vendors == ["Waves Crate"])
        #expect(launch.startScan)
        #expect(launch.fixtureRoot == nil)
        #expect(launch.removeAfterScan == false)
    }

    /// The query decides whether vendors apply to a file search. The parser keeps every value.
    @Test func fileSearchPreservesRepeatedArguments() {
        let launch = LaunchArguments(arguments: ["--vendor", "Waves Crate", "--files", "--vendor", "FabFilter",
                                                 "--name", "Terrain", "--name", "Terrain"])
        #expect(launch.target == .files)
        #expect(launch.vendors == ["Waves Crate", "FabFilter"])
        #expect(launch.products == ["Terrain", "Terrain"])
    }

    @Test func unknownArgumentsDoNotHideLaterOptions() {
        let launch = LaunchArguments(arguments: ["--unknown", "--show", "history",
                                                 "--filter", "Terrain FX", "--remove"])
        #expect(launch.show == "history")
        #expect(launch.filter == "Terrain FX")
        #expect(launch.removeAfterScan)
        #expect(launch.startScan == false)
        #expect(launch.fixtureRoot == nil)
    }

    /// A script with a missing or relative fixture path must not silently select the real disk.
    @Test func invalidFixturePathsArePreservedForValidation() throws {
        #expect(LaunchArguments(arguments: ["--fixture"]).fixtureRoot == "")
        #expect(LaunchArguments(arguments: ["--fixture", "test/disk"]).fixtureRoot == "test/disk")
        let f = try Fixture()
        let missing = f.sys("/missing")
        #expect(LaunchArguments(arguments: ["--fixture", missing]).fixtureRoot == missing)
    }

    @Test func anOptionTakesTheNextArgumentEvenWhenItLooksLikeAFlag() {
        let launch = LaunchArguments(arguments: ["--fixture", "--scan", "--remove"])
        #expect(launch.fixtureRoot == "--scan")
        #expect(launch.startScan == false)
        #expect(launch.removeAfterScan)
    }

    /// Recreate the Mac's /tmp link inside the fixture so both spellings refer to the same disk.
    @Test func anAbsoluteFixturePathResolvesSymbolicLinks() throws {
        let f = try Fixture()
        try f.directory(f.sys("/private/tmp/Test Disk"))
        try FileManager.default.createSymbolicLink(atPath: f.sys("/tmp"), withDestinationPath: "private/tmp")
        let launch = LaunchArguments(arguments: ["--fixture", f.sys("/tmp/Test Disk"), "--scan", "--remove"])
        #expect(launch.fixtureRoot == real(f.root) + "/private/tmp/Test Disk")
        #expect(launch.startScan)
        #expect(launch.removeAfterScan)
    }

    @Test func windowDimensionsIncludeBothLimits() {
        let normal = LaunchArguments(arguments: ["--window", "1200x800"])
        #expect(normal.windowSize == WindowSize(width: 1200, height: 800))
        let limits = LaunchArguments(arguments: ["--window", "200x10000"])
        #expect(limits.windowSize == WindowSize(width: 200, height: 10_000))
    }

    @Test(arguments: ["100x100", "199x800", "1200x10001", "abc", "1200", "1200x800x600"])
    func invalidWindowSizesAreIgnored(_ value: String) {
        #expect(LaunchArguments(arguments: ["--window", value]).windowSize == nil)
    }

    /// The parser skips nonnumeric components and keeps the previous size if the next one is invalid.
    @Test func theLastValidWindowSizeWins() {
        let launch = LaunchArguments(arguments: ["--window", "900x600", "--window", "1200.5xabcx800",
                                                 "--window", "abc"])
        #expect(launch.windowSize == WindowSize(width: 1200.5, height: 800))
    }

    // MARK: Token input

    @Test func pastedProductNamesKeepTheirOrderAndInternalSpaces() {
        var tokens: [String] = []
        var draft = "Terrain, Terrain FX;  Pro-Q 3\n"
        TokenInput.commit(&draft, into: &tokens)
        #expect(tokens == ["Terrain", "Terrain FX", "Pro-Q 3"])
        #expect(draft.isEmpty)
    }

    @Test func repeatedNamesKeepTheFirstSpellingAcrossAndWithinDrafts() {
        var tokens = ["Terrain"]
        var draft = " terrain \nPro-Q 3; PRO-Q 3"
        TokenInput.commit(&draft, into: &tokens)
        #expect(tokens == ["Terrain", "Pro-Q 3"])
        #expect(draft.isEmpty)
    }

    @Test(arguments: ["", "  \t ", ",,; \n;\t, ", " terrain "])
    func aDraftWithNoNewTokensIsStillCleared(_ input: String) {
        var tokens = ["Terrain"]
        var draft = input
        TokenInput.commit(&draft, into: &tokens)
        #expect(tokens == ["Terrain"])
        #expect(draft.isEmpty)
    }

    // MARK: Russian plural forms

    @Test(arguments: [1, 21, 101, -1])
    func countsEndingInOneExceptElevenTakeTheOneForm(_ count: Int) {
        #expect(RussianPlural.form(for: count) == .one)
    }

    @Test(arguments: [2, 3, 4, 22, -2])
    func twoThroughFourOutsideTheTeensTakeTheFewForm(_ count: Int) {
        #expect(RussianPlural.form(for: count) == .few)
    }

    @Test(arguments: [0, 5, 11, 12, 13, 14, 25, 111, 112, -14, Int.max])
    func teensAndOtherEndingsTakeTheManyForm(_ count: Int) {
        #expect(RussianPlural.form(for: count) == .many)
    }

    /// The absolute value of the smallest signed integer does not fit in an Int.
    @Test func theMinimumIntegerTakesTheManyForm() {
        #expect(RussianPlural.form(for: Int.min) == .many)
    }
}
