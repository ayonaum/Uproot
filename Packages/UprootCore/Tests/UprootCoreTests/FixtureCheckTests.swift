import Foundation
import Testing
@testable import UprootCore

/// Only an intentionally marked tree with its own home may be used for automatic removal.
@Suite struct FixtureCheckTests {
    @Test func aMarkedFixtureIsAccepted() throws {
        let f = try Fixture()
        try f.file(f.sys("/.uproot-fixture"))
        #expect(FixtureCheck.problem(at: f.root) == nil)
    }

    @Test func aTesterHomeAloneIsNotAMarker() throws {
        let f = try Fixture()
        #expect(FixtureCheck.problem(at: f.root) == .invalidMarker)
    }

    @Test func aLinkedMarkerIsRefused() throws {
        let f = try Fixture()
        let marker = try f.file(f.sys("/other"))
        try FileManager.default.createSymbolicLink(atPath: f.sys("/.uproot-fixture"), withDestinationPath: marker)
        #expect(FixtureCheck.problem(at: f.root) == .invalidMarker)
    }

    /// Either component could point an unattended removal at another home folder.
    @Test func neitherUsersNorTesterMayBeALink() throws {
        let f = try Fixture()
        for component in ["/Users", "/Users/tester"] {
            let root = f.sys("/tree" + component)
            try f.file(root + "/.uproot-fixture")
            try f.directory((root + component as NSString).deletingLastPathComponent)
            try FileManager.default.createSymbolicLink(atPath: root + component, withDestinationPath: f.sys(component))
            #expect(FixtureCheck.problem(at: root) == .invalidTester)
        }
    }

    /// A Mac can have a real account named tester on its Data volume.
    @Test func systemRootsAndRelativePathsAreRefused() {
        #expect(FixtureCheck.problem(at: "/") == .invalidRoot)
        #expect(FixtureCheck.problem(at: "/System/Volumes/Data") == .systemVolume)
        #expect(FixtureCheck.problem(at: ".") == .invalidRoot)
    }
}
