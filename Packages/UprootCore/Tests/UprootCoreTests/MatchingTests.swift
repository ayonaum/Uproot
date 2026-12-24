import Foundation
import os
import Testing
@testable import UprootCore

@Suite struct MatchingTests {
    private func kind(_ term: String, _ name: String, role: SearchTerm.Role = .product) -> MatchKind? {
        guard let term = SearchTerm(term, role: role) else { return nil }
        return TermMatcher.match(term, in: NameFolding.fold(name))?.kind
    }

    @Test func foldingDropsSeparatorsAndCase() {
        #expect(String(decoding: NameFolding.fold("Safe_Exam Browser-3.7.dmg").bytes, as: UTF8.self) == "safeexambrowser37dmg")
        #expect(NameFolding.fold("Safe Exam Browser.app").stemLength == "safeexambrowser".count)
    }

    @Test func everySpellingOfANameMatchesExactly() {
        for name in ["SafeExamBrowser", "Safe Exam Browser.app", "safe-exam-browser", "Safe_Exam_Browser.lnk", "Safe+Exam+Browser.lnk"] {
            #expect(kind("Safe Exam Browser", name) == .exact, "\(name)")
        }
    }

    @Test func versionSuffixStillCountsAsTheProduct() {
        #expect(kind("SafeExamBrowser", "SafeExamBrowser-3.7.1.1.dmg") == .exact)
        #expect(kind("FL Studio", "FL Studio 2025.app") == .exact)
        #expect(kind("Terrain", "Terrain v1.0.0 [Mac]") == .exact)
    }

    @Test func siblingProductIsOnlyAPrefix() {
        #expect(kind("Terrain", "Terrain FX.app") == .prefix)
        #expect(kind("Terrain", "TerrainFX.vst3") == .prefix)
        #expect(kind("Terrain", "Terrain Crack Install.log") == .prefix)
    }

    @Test func reverseDNSComponentsAreIdentifierMatches() {
        #expect(kind("Terrain", "com.wavescrate.terrain.plist") == .identifier)
        #expect(kind("SafeExamBrowser", "org.safeexambrowser.SafeExamBrowser.plist") == .identifier)
        #expect(kind("zoom", "us.zoom.xos.plist") == .identifier)
        #expect(kind("com.tw93.MoleApp", "com.tw93.MoleApp.systemhelper.plist", role: .identifier) == .prefix)
        #expect(kind("com.wavescrate.terrain", "com.wavescrate.terrain.savedState", role: .identifier) == .exact)
    }

    @Test func wordsAndPartialsAreWeaker() {
        #expect(kind("Terrain", "Abstract Terrain Objects Circle.zla") == .word)
        #expect(kind("Terrain", "UnityEngine.TerrainModule.dll") == .word)
        #expect(kind("Terrain", "com.wavescrate.terrainfx.au") == .partial)
        #expect(kind("Terrain", "subterraineous") == .partial)
    }

    /// The false positives from the terminal log: a search for "SEB" kept finding people called Sebastian.
    @Test func shortTermsMatchWholeWordsOnly() {
        #expect(kind("SEB", "Sebastian Furrer") == nil)
        #expect(kind("SEB", "Hugo Sebastian.jpg") == nil)
        #expect(kind("SEB", "TkSEb_SG_IRGibbsLastTank_1908_Cut_PP.rev") == nil)
        #expect(kind("SEB", "Belle & Sebastien") == nil)
        #expect(kind("SEB", "SEBConfigTool.exe") == .prefix)
        // "x64" is a platform tag, so this is SEB itself.
        #expect(kind("SEB", "seb_x64.dll") == .exact)
        #expect(kind("zoom", "zoomus.plist") == nil)
        #expect(kind("zoom", "ZoomOpener.app") == .prefix)
    }

    /// Plug-in names are full of these: a short name with a digit or a separator of its own.
    @Test func shortTermsKeepTheirOwnWordBreaks() {
        #expect(kind("Pro-Q", "Pro-Q 3.vst3") == .exact)
        #expect(kind("RX 10", "RX 10 Audio Editor.app") == .prefix)
        #expect(kind("DX7", "DX7 Presets") == .prefix)
        #expect(kind("C1", "Waves C1 comp.vst3") == .word)
        #expect(kind("VST3", "Serum.vst3") == .word)
        // Still one whole word of the name, nothing longer.
        #expect(kind("S1", "S1000 Samples") == nil)
        #expect(kind("DX7", "PDX70.bin") == nil)
    }

    @Test func extensionMatchIsFlagged() throws {
        let term = try #require(SearchTerm("SEB", role: .product))
        let match = try #require(TermMatcher.match(term, in: NameFolding.fold("config.seb")))
        #expect(match.kind == .word)
        #expect(match.isExtension)
    }

    @Test func nonLatinNamesFoldToo() {
        #expect(kind("Программа", "ПРОГРАММА установка.pkg") == .prefix)
        #expect(kind("Séb", "seb.app") == .exact)
    }

    @Test func termsNeedTwoCharacters() {
        #expect(SearchTerm("a", role: .product) == nil)
        #expect(SearchTerm(" - ", role: .product) == nil)
        #expect(SearchTerm("ab", role: .product) != nil)
    }

    @Test func distinctiveness() throws {
        #expect(try #require(SearchTerm("SafeExamBrowser", role: .product)).isDistinctive)
        #expect(try #require(SearchTerm("Terrain FX", role: .product)).isDistinctive)
        #expect(try #require(SearchTerm("Terrain", role: .product)).isDistinctive == false)
        #expect(try #require(SearchTerm("zoom", role: .product)).isDistinctive == false)
    }

    @Test func vendorOnlyQueryIsTreatedAsProduct() {
        let terms = SearchQuery(products: [], vendors: ["Waves Crate"]).termSet()
        #expect(terms.products.count == 1)
        #expect(terms.vendors.isEmpty)
    }

    @Test func prefilterAgreesWithFullFold() {
        let terms = SearchQuery(products: ["Safe Exam Browser"]).termSet()
        var scratch: [UInt8] = []
        let name = Array("Safe_Exam_Browser_2026.log".utf8)
        let isASCII = name.withUnsafeBufferPointer { NameFolding.squashASCII($0, into: &scratch) }
        #expect(isASCII)
        #expect(terms.mayMatch(scratch))
        #expect(scratch == NameFolding.fold("Safe_Exam_Browser_2026.log").bytes)
    }

    /// A fixed seed makes a failure reproducible even when the suite runs in parallel.
    private struct Generator: RandomNumberGenerator {
        var seed: UInt64

        mutating func next() -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return seed
        }
    }

    /// Seed some names with real terms so a false negative cannot hide among unrelated names.
    @Test func unicodePrefilterNeverLosesAMatch() throws {
        var generator = Generator(seed: 0x15B_E11_05)
        let ascii = (0...127).compactMap { Unicode.Scalar($0) }
        let letters = "АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯабвгдеёжзийклмнопрстуфхцчшщъыьэюяіІїЇ"
            + "ÀáÉèêÇÑñÖüßÆøıİŁǆḞẞΆΩΑαβΓσςίԱԲՀայאבגדالعربية中文東京あがヒカナ한글각ＡＢＣ１２３·"
        let alphabet = ascii + letters.unicodeScalars
        let extras = ["\u{0301}", "\u{034F}", "e\u{0301}", "и\u{0306}", "か\u{3099}", "😀", "👩‍💻",
                      "—", "…", "·", "№", "Ⅻ", "\u{2028}", "\u{1100}\u{1161}", "가\u{11A8}"]
        let inserts = ["Terrain", "Ｔｅｒｒａｉｎ", "СИБЕЛИУС", "Café", "Cafe\u{0301}", "ＡＢＣ１２３", "SEB", "Sebastian"]
        let queries = [SearchQuery(products: ["Terrain", "SEB", "ABC123"]).termSet(),
                       SearchQuery(products: ["Сибелиус"], vendors: ["Café"]).termSet()]
        var scratch = [UInt8]()
        var accepted = 0
        var matches = [Int](repeating: 0, count: queries.count)
        for index in 0..<100_000 {
            var name = ""
            if index.isMultiple(of: 4) { name += extras.randomElement(using: &generator) ?? "" }
            for _ in 0..<Int.random(in: 1...32, using: &generator) {
                name.unicodeScalars.append(alphabet[Int.random(in: alphabet.indices, using: &generator)])
            }
            if index.isMultiple(of: 3), let term = inserts.randomElement(using: &generator) {
                name += "-\(term).app"
            }
            let folded = NameFolding.fold(name)
            let fast = Array(name.utf8).withUnsafeBufferPointer { NameFolding.squashUTF8($0, into: &scratch) }
            guard fast else { continue }
            accepted += 1
            try #require(scratch == folded.bytes, "Name \(index): \(name.debugDescription)")
            for (position, terms) in queries.enumerated() where !terms.evaluate(folded).isEmpty {
                matches[position] += 1
                try #require(terms.mayMatch(scratch), "Name \(index): \(name.debugDescription)")
            }
        }
        #expect(accepted > 50_000)
        #expect(accepted < 100_000)
        #expect(matches.allSatisfy { $0 > 0 })
    }

    /// Check all possible table keys against Foundation independently of the table used by fold.
    @Test func everyCachedScalarPreservesFoldingAndComposition() throws {
        var scratch = [UInt8]()
        var accepted = 0
        for value in 0x80...0xFFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let text = String(scalar)
            guard Array(text.utf8).withUnsafeBufferPointer({ NameFolding.squashUTF8($0, into: &scratch) }) else {
                continue
            }
            accepted += 1
            let properties = scalar.properties
            let kept = properties.numericType != nil || properties.isUppercase || properties.isAlphabetic
            let original = kept ? text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                               locale: nil) : ""
            try #require(scratch.elementsEqual(original.utf8), "\(scalar.debugDescription)")
            try #require(scratch == NameFolding.fold(text).bytes, "\(scalar.debugDescription)")
            try #require(properties.canonicalCombiningClass == .notReordered)
            for pair in [text, "a" + text, text + "a", text + text] {
                let normalized = pair.precomposedStringWithCanonicalMapping
                try #require(pair.utf8.elementsEqual(normalized.utf8), "\(scalar.debugDescription)")
            }
        }
        #expect(accepted > 30_000)
    }

    /// NFD, class-zero marks, jamo and noncanonical singletons all need the full NFC pass.
    @Test func fastFoldingOnlyAcceptsIndependentScalars() {
        var scratch = [UInt8]()
        for name in ["Отчёт за 2024 год финал.docx", "ёЙії", "Æøıİß", "Αθήνα", "Հայ", "עברית", "العربية",
                     "東京", "がカナ", "한글", "ＡＢＣ１２３", "·"] {
            let fast = Array(name.utf8).withUnsafeBufferPointer { NameFolding.squashUTF8($0, into: &scratch) }
            #expect(fast, "\(name)")
            #expect(scratch == NameFolding.fold(name).bytes, "\(name)")
        }
        for name in ["\u{0301}", "Cafe\u{0301}", "\u{034F}", "\u{037E}", "\u{0387}", "a\u{05B0}", "\u{0651}",
                     "か\u{3099}", "は\u{309A}", "\u{1100}\u{1161}", "가\u{11A8}", "\u{09C7}\u{09BE}",
                     "🎧", "—", "…", "№", "Ⅻ", "\u{2028}"] {
            let fast = Array(name.utf8).withUnsafeBufferPointer { NameFolding.squashUTF8($0, into: &scratch) }
            #expect(!fast, "\(name.debugDescription)")
        }
    }

    /// A malformed suffix must never pass the prefilter and become a replacement character in a path.
    @Test func fastFoldingRejectsInvalidUTF8() {
        var scratch = [UInt8]()
        let invalid: [[UInt8]] = [[0x80], [0xC0, 0xAF], [0xC1, 0x81], [0xD0], [0xD0, 0x61], [0xE0, 0x91, 0x90],
                                  [0xE3], [0xE3, 0x81], [0xE3, 0x41, 0x82], [0xE3, 0x81, 0x41], [0xED, 0xA0, 0x80],
                                  [0xF0, 0x90, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xFF]]
        for suffix in invalid {
            let bytes = Array("Отчёт".utf8) + suffix
            let fast = bytes.withUnsafeBufferPointer { NameFolding.squashUTF8($0, into: &scratch) }
            #expect(!fast, "\(suffix)")
            #expect(bytes.withUnsafeBufferPointer(HitCollector.decodeName) == nil)
        }
    }

    /// Multi-byte letters and expansions keep a single boundary on their first byte.
    @Test func unicodeFoldingKeepsWordAndExtensionBoundaries() {
        let folded = NameFolding.fold("com.ÉßЯ2.app")
        #expect(folded.bytes == Array("comessя2app".utf8))
        #expect(folded.boundaries == [3, 0, 0, 3, 0, 0, 1, 0, 1, 3, 0, 0])
        #expect(folded.stemLength == 9)
        #expect(folded.isReverseDNS)
        #expect(folded == NameFolding.fold("com.E\u{0301}ßЯ2.app"))
    }

    /// The visitor should fill the reusable buffer even when the first byte is non-ASCII.
    @Test func visitorPrefiltersCyrillicFilesAndOpensUnmatchedFolders() throws {
        let f = try Fixture()
        let query = SearchQuery(products: ["Terrain"])
        let layout = ScanLayout(environment: f.environment, options: query.options)
        let collector = HitCollector(terms: query.termSet(), layout: layout,
                                     placement: PlacementResolver(environment: f.environment),
                                     options: query.options, excludes: [])
        var scratch = [UInt8]()
        let parent = WalkDirectory(path: f.home, remainingDepth: .max)
        let report = "Отчёт за 2024 год финал.docx"
        let file = Array(report.utf8).withUnsafeBufferPointer {
            collector.visit(parent: parent, name: $0, type: .file, scratch: &scratch)
        }
        #expect(file == nil)
        #expect(scratch == NameFolding.fold(report).bytes)
        let directory = Array("Настройки".utf8).withUnsafeBufferPointer {
            collector.visit(parent: parent, name: $0, type: .directory, scratch: &scratch)
        }
        #expect(directory?.path == f.user("Настройки"))
        #expect(collector.hits.isEmpty)
    }

    /// A named exclusion applies everywhere, while a path exclusion only applies under its own parent.
    @Test func directoryRestrictionsKeepTheirScopeDuringUnicodeSearch() async throws {
        let f = try Fixture()
        let hidden = ["node_modules/Сибелиус", ".git/Terrain", "Library/Mail/Сибелиус",
                      "Library/Containers/More/Сибелиус", "Музыка/Сирена"]
        let visible = ["Library/Containers/Сибелиус", "Музыка/Mail/Сибелиус", "Музыка/Containers/More/Сибелиус",
                       "Музыка/Ｔｅｒｒａｉｎ", "Музыка/TerrA\u{0301}in"]
        for path in hidden + visible { try f.file(f.user(path)) }
        let result = await f.scan(["Сибелиус", "Terrain", "node_modules"], target: .files)
        #expect(Set(result.items.map(\.path)) == Set(visible.map(f.user)))
    }

    /// Several roots let workers compete for the last slot. The walker keeps running after the callback.
    @Test(arguments: [0, 10, 30, 31, nil] as [Int?])
    func concurrentFileHitsRespectTheLimit(_ limit: Int?) throws {
        let f = try Fixture()
        let query = SearchQuery(target: .files, products: ["log"])
        let layout = ScanLayout(environment: f.environment, options: query.options)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let collector = HitCollector(terms: query.termSet(), layout: layout,
                                     placement: PlacementResolver(environment: f.environment),
                                     options: query.options, excludes: [], listsInsideMatches: true,
                                     hitLimit: limit, onLimitReached: { calls.withLock { $0 += 1 } })
        let roots = (0..<6).map { WalkDirectory(path: f.user("Batch \($0)"), remainingDepth: .max) }
        for root in roots {
            for index in 0..<5 { try f.file(root.path + "/Report \(index).log") }
        }
        let walker = ParallelWalker(threadCount: 4, visit: collector.visit, onUnreadable: collector.noteUnreadable)
        #expect(collector.limitReached == (limit == 0))
        walker.run(roots: roots)
        let reached = limit.map { $0 <= 30 } ?? false
        #expect(walker.snapshot.entriesVisited == 30)
        #expect(collector.hits.count == min(limit ?? 30, 30))
        #expect(collector.limitReached == reached)
        #expect(calls.withLock { $0 } == (reached ? 1 : 0))
    }
}
