import Foundation
import Testing
@testable import UprootCore

/// What the scan must not tick for removal, from the security audit of 2026-12-19 (SECURITY_REPORT.md).
/// Each test turns one of the audit's experiments into the outcome that is safe.
@Suite struct PreselectionTests {
    private func checked(_ result: ScanResult, in f: Fixture) -> [String] {
        ResultBoard(items: result.items).checked.map(f.environment.display).sorted()
    }

    // MARK: V-05 — standard folders the table did not list

    /// On the owner's Mac `uproot-scan Ruby` ticked /Library/Ruby and `uproot-scan Bluetooth`
    /// ticked /Library/Bluetooth, both to be removed with an administrator's password.
    @Test func standardFoldersMissingFromTheTableAreNotOffered() async throws {
        let f = try Fixture()
        let folders = ["/Library/Ruby", "/Library/Security", "/Library/Bluetooth", "/Library/User Template",
                       "/Library/Preferences"]
        for folder in folders {
            try f.file(f.sys(folder) + "/inside/file")
        }
        try f.file(f.sys("/Library/Ruby/Gems/2.6.0/gems/rake-13.0/rake.gemspec"))
        try f.file(f.sys("/Library/Security/SecurityAgentPlugins/Sign-In.bundle/Contents/x"))
        // A program's own folders next to them are still found.
        let support = try f.file(f.sys("/Library/Application Support/Ruby/settings.json"))
        let utility = f.sys("/Library/Bluetooth Utility")
        try f.file(utility + "/data.bin")

        let result = await f.scan(["Ruby", "Security", "Bluetooth", "User Template", "Preferences"])
        let resolver = PlacementResolver(environment: f.environment)
        for folder in folders {
            #expect(resolver.isProtected(f.sys(folder)), "\(folder)")
            #expect(result.item(f.sys(folder)) == nil, "\(folder)")
        }
        // Nothing inside a folder of macOS's layout is an install slot by name alone.
        #expect(result.relevance(f.sys("/Library/Security/SecurityAgentPlugins")) != .high)
        #expect(result.relevance((support as NSString).deletingLastPathComponent) == .high)
        // Directly in /Library a name is not enough: shown, not ticked.
        #expect(result.relevance(utility) == .medium)
        #expect(checked(result, in: f) == ["/Library/Application Support/Ruby"])
    }

    /// The data of the built-in apps is protected with all it holds, and so are the system's
    /// databases in /private/var/db and the folders the table looks through, such as ByHost.
    @Test func whatTheSystemKeepsIsProtectedWithItsContents() throws {
        let f = try Fixture()
        let resolver = PlacementResolver(environment: f.environment)
        let protected = [
            f.user("Library/Mail/V10/MailData/Envelope Index"), f.user("Library/Photos/Libraries/x"),
            f.user("Library/Weather"), f.user("Library/SafariSafeBrowsing"),
            f.user("Library/Application Support/Knowledge/knowledgeC.db"),
            f.user("Library/Preferences/ByHost"), f.sys("/Library/Preferences/ByHost"),
            f.sys("/Library/Logs/DiagnosticReports"), f.sys("/Library/Apple/usr/bin/x"),
            f.sys("/Library/User Template/Non_localized/Library"),
            f.sys("/private/var/db/dslocal"), f.sys("/private/var/db/auth.db"),
        ]
        for path in protected {
            #expect(resolver.isProtected(path), "\(f.environment.display(path))")
        }
        let open = [
            f.user("Library/Preferences/ByHost/com.example.gadget.1234.plist"),
            f.sys("/Library/Logs/DiagnosticReports/Gadget_2026-12-01.ips"),
            f.sys("/Library/Ruby/Gems/2.6.0/gems/gadget-1.0"),
            f.sys("/Library/Application Support/Gadget"), f.user("Library/Mailbox Tools"),
            f.sys("/private/var/db/receipts/dev.example.gadget.pkg.plist"),
        ]
        for path in open {
            #expect(!resolver.isProtected(path), "\(f.environment.display(path))")
        }
    }

    /// A program's folder directly in a Library folder is still found, and ticked when its
    /// installer package vouches for it; its name alone is not enough.
    @Test func aDirectChildOfLibraryNeedsMoreThanItsName() async throws {
        let f = try Fixture()
        let system = f.sys("/Library/Gizmo")
        let user = f.user("Library/Gizmo")
        try f.file(system + "/data.bin")
        try f.file(user + "/presets.json")
        let named = await f.scan(["Gizmo"])
        #expect(named.relevance(system) == .medium)
        #expect(named.relevance(user) == .medium)
        #expect(checked(named, in: f).isEmpty)

        try f.receipt("dev.example.gizmo.pkg", payload: ["Library/Gizmo", "Library/Gizmo/data.bin"])
        let packaged = await f.scan(["Gizmo"])
        let item = try #require(packaged.item(system))
        #expect(item.relevance == .high)
        #expect(item.reasons.contains(.installedByPackage(id: "dev.example.gizmo.pkg")))
        #expect(packaged.relevance(user) == .medium)
    }

    // MARK: V-06 — identifiers from forged or general bundles

    /// A1-01 of the audit: a "Gadget.app" whose identifier was "co.m" or "com.othervendor" ticked
    /// another vendor's root daemon and preferences. Only an identifier that names the product
    /// finds anything now.
    @Test func aForgedIdentifierDoesNotDragInOtherVendors() async throws {
        for identifier in ["dev.example.gadget", "co.m", "com.othervendor", "c.o.m.x"] {
            let f = try Fixture()
            try f.bundle(f.sys("/Applications/Gadget.app"), identifier: identifier)
            let daemon = try f.file(f.sys("/Library/LaunchDaemons/com.othervendor.daemon.plist"))
            let prefs = try f.file(f.user("Library/Preferences/com.othervendor.app.plist"))
            let support = f.sys("/Library/Application Support/com.thirdparty.helper")
            try f.file(support + "/state.db")
            let group = f.user("Library/Group Containers/group.com.othervendor.shared")
            try f.directory(group)
            let own = try f.file(f.user("Library/Preferences/dev.example.gadget.plist"))

            let result = await f.scan(["Gadget"])
            for path in [daemon, prefs, support, group] {
                #expect(result.item(path) == nil, "\(identifier): \(f.environment.display(path))")
            }
            let control = identifier == "dev.example.gadget"
            #expect(result.identifiers == (control ? [identifier] : []), "\(identifier)")
            // The product's own settings are found by name in any case.
            #expect(result.relevance(own) == .high, "\(identifier)")
            #expect(result.item(own)?.reasons.contains(.bundleIdentifier(id: identifier)) == control, "\(identifier)")
        }
    }

    /// An identifier of the right shape that does not name the product finds files for review only:
    /// no launch job, package or daemon is ticked on its strength.
    @Test func anIdentifierThatDoesNotNameTheProductTicksNothing() async throws {
        let f = try Fixture()
        try f.bundle(f.sys("/Applications/Gadget.app"), identifier: "com.othervendor.daemon")
        let daemon = f.sys("/Library/LaunchDaemons/com.othervendor.daemon.plist")
        try f.plist(daemon, ["Label": "com.othervendor.daemon", "Program": "/usr/local/libexec/otherd",
                             "AssociatedBundleIdentifiers": ["com.othervendor.daemon"]])
        try f.receipt("com.othervendor.daemon.pkg", payload: ["Library/LaunchDaemons/com.othervendor.daemon.plist"])

        let result = await f.scan(["Gadget"])
        #expect(result.identifiers == ["com.othervendor.daemon"])
        #expect(result.relevance(daemon) == .medium)
        #expect(result.items.first { $0.kind == .receipt }?.relevance != .high)
        #expect(checked(result, in: f) == ["/Applications/Gadget.app"])
    }

    /// The bundle of the experiment lay in Downloads, where anybody's file may lie.
    @Test func aBundleOutsideTheInstallPlacesContributesNoIdentifier() async throws {
        let f = try Fixture()
        try f.bundle(f.user("Downloads/Gadget.app"), identifier: "dev.example.gadget")
        try f.bundle(f.user("Desktop/Gadget.app"), identifier: "com.othervendor.daemon")
        let daemon = try f.file(f.sys("/Library/LaunchDaemons/com.othervendor.daemon.plist"))

        let result = await f.scan(["Gadget"])
        #expect(result.identifiers.isEmpty)
        #expect(result.item(daemon) == nil)
        #expect(checked(result, in: f).isEmpty)
    }

    @Test func onlySpecificIdentifiersAreSearchedFor() {
        for good in ["us.zoom.xos", "com.wavescrate.terrain", "com.fabfilter.Pro-Q.3", "com.image-line.flstudio"] {
            #expect(BundleInspector.isSpecific(good), "\(good)")
        }
        for bad in ["co.m", "com.othervendor", "c.o.m", "com.x.gadget", "com..gadget", "com.apple.Notes", "gadget"] {
            #expect(!BundleInspector.isSpecific(bad), "\(bad)")
        }
    }

    // MARK: V-11 — "drive_c" outside a Wine bottle

    /// A1-07 of the audit: a backup of an old PC in Documents, with its "drive_c", was taken for
    /// a Wine bottle and its folders were ticked.
    @Test func driveCOutsideABottleIsStillTheUsersOwn() async throws {
        let f = try Fixture()
        let backup = f.user("Documents/Old PC backup/drive_c/Program Files/Gizmo")
        try f.file(backup + "/Projects/report.docx")
        let plain = f.user("Documents/Old PC/Program Files/Gizmo")
        try f.file(plain + "/Projects/report.docx")
        let wine = f.user(".wine/drive_c/Program Files/Gizmo")
        try f.file(wine + "/gizmo.exe")

        let result = await f.scan(["Gizmo"])
        for path in [backup, plain] {
            let item = try #require(result.item(path), "\(f.environment.display(path))")
            #expect(item.relevance == .medium)
            #expect(item.reasons.contains(.personalLocation))
        }
        // A real prefix of plain Wine is still a Windows disk.
        #expect(result.relevance(wine) == .high)
        #expect(result.item(wine)?.category == .windows)

        let resolver = PlacementResolver(environment: f.environment)
        let whisky = resolver.resolve(path: f.user("Library/Containers/com.isaacmarovitz.Whisky/Bottles/B1/drive_c/Program Files/Gizmo"))
        #expect(whisky.category == .windows && whisky.installSlot)
        let menu = resolver.resolve(path: f.user("Documents/Bottles/Old/desktopdata/cxmenu/Gizmo.lnk"))
        #expect(menu.category != .windows && menu.personal)
    }

    // MARK: V-29 — reading a property list

    /// A name swapped for a pipe must not hang the scan; the descriptor that is checked is the one read.
    @Test(.timeLimit(.minutes(1))) func aPipeNamedInfoPlistIsIgnored() async throws {
        let f = try Fixture()
        let app = try f.bundle(f.sys("/Applications/Gadget.app"))
        #expect(mkfifo(app + "/Contents/Info.plist", 0o644) == 0)

        let result = await f.scan(["Gadget"])
        #expect(result.relevance(app) == .high)
        #expect(result.identifiers.isEmpty)
        #expect(PropertyList.dictionary(atPath: app + "/Contents/Info.plist") == nil)
    }

    @Test func aPropertyListOverTheLimitIsNotRead() throws {
        let f = try Fixture()
        let big = try f.file(f.user("big.plist"))
        #expect(truncate(big, PropertyList.sizeLimit + 1) == 0)
        #expect(PropertyList.dictionary(atPath: big) == nil)
        try f.plist(f.user("small.plist"), ["CFBundleIdentifier": "dev.example.gadget"])
        #expect(PropertyList.dictionary(atPath: f.user("small.plist"))?["CFBundleIdentifier"] as? String == "dev.example.gadget")
    }

    // MARK: V-33 — paths from a receipt

    /// An install prefix that climbs out with ".." names a place other than the one it spells.
    @Test func receiptPathsAreNormalizedAndNeverClimb() throws {
        let f = try Fixture()
        try f.file(f.sys("/Library/Application Support/VideoKit/engine.dylib"))
        try f.receipt("dev.example.climb.pkg", prefix: "/Applications/../Library/Application Support",
                      payload: ["VideoKit/engine.dylib"])
        try f.receipt("dev.example.plain.pkg", prefix: "/Library//./Application Support/",
                      payload: ["VideoKit/engine.dylib"])

        let receipts = Receipts(environment: f.environment, placement: PlacementResolver(environment: f.environment))
        #expect(receipts.payload(of: receipts.record(for: "dev.example.climb.pkg")).isEmpty)
        #expect(receipts.payload(of: receipts.record(for: "dev.example.plain.pkg")).sorted() == [
            f.sys("/Library/Application Support/VideoKit"),
            f.sys("/Library/Application Support/VideoKit/engine.dylib"),
        ])
    }

    // MARK: V-35 — folders promoted for what they hold

    /// A folder that is macOS's own stays unticked even when everything in it was found.
    @Test func aFolderOfMacOSIsNotPromotedForWhatItHolds() async throws {
        let f = try Fixture()
        let system = f.user("Library/Application Support/com.apple.acme")
        try f.file(system + "/Gadget/settings.json")
        let vendor = f.user("Library/Application Support/Acme")
        try f.file(vendor + "/Gadget/settings.json")

        let result = await f.scan(["Gadget"], vendors: ["Acme"])
        #expect(result.relevance(system + "/Gadget") == .high)
        let item = try #require(result.item(system))
        #expect(item.relevance == .medium)
        #expect(!item.reasons.contains(.holdsOnlyFoundItems))
        // An ordinary vendor folder with nothing else in it still goes whole.
        #expect(result.item(vendor)?.reasons.contains(.holdsOnlyFoundItems) == true)
        #expect(result.relevance(vendor) == .high)
    }

    /// Personal files are never ticked, not even a folder whose every item is.
    @Test func theUsersOwnFolderIsNotPromotedForWhatItHolds() throws {
        let f = try Fixture()
        let folder = f.user("Documents/Acme")
        let inner = try f.file(folder + "/gadget.cfg")
        let terms = SearchQuery(products: ["Gadget"], vendors: ["Acme"]).termSet()
        var assembler = Assembler(environment: f.environment, resolver: PlacementResolver(environment: f.environment),
                                  terms: terms)
        assembler.add(hit: RawHit(path: folder, type: .directory, isBundle: false,
                                  evaluation: terms.evaluate(NameFolding.fold("Acme"))))
        // Vouched for by something other than its name, as a launch job is.
        assembler.add(hit: RawHit(path: inner, type: .file, isBundle: false, evaluation: NameEvaluation(),
                                  forcedRelevance: .high))

        let item = try #require(assembler.finish().first { $0.path == folder })
        #expect(item.relevance != .high)
        #expect(!item.reasons.contains(.holdsOnlyFoundItems))
    }
}
