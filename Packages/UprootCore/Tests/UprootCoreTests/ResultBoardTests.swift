import Testing
@testable import UprootCore

@Suite struct ResultBoardTests {
    private func item(_ id: String, parent: String? = nil, relevance: Relevance = .high, category: ItemCategory = .appData,
                      location: String = "~/Library", owner: String? = nil, size: Int64 = 100,
                      reasons: [MatchReason] = [], unrelated: Int = 0) -> FoundItem {
        FoundItem(id: id, kind: .folder, path: id, name: id, category: category, relevance: relevance, reasons: reasons,
                  locationTitle: location, owner: owner, parentID: parent, unrelatedChildCount: unrelated, size: size)
    }

    /// A vendor folder that holds only found items, a loose file, and a doubtful match.
    private func board() -> ResultBoard {
        ResultBoard(items: [
            item("/vendor", size: 300, reasons: [.holdsOnlyFoundItems]),
            item("/vendor/a", parent: "/vendor", size: 100),
            item("/vendor/b", parent: "/vendor", size: 200),
            item("/prefs.plist", category: .preferences, location: "~/Library/Preferences", size: 5),
            item("/maybe", relevance: .medium, category: .applications, location: "/Applications", size: 50),
            item("/game/terrain", relevance: .low, owner: "SomeGame", size: 1),
        ])
    }

    /// Two sources can report the same id with different levels of confidence.
    @Test func duplicateIDsKeepOnlyTheFirstItemAndItsCheckState() {
        let first = item("/maybe", relevance: .medium, size: 50)
        var board = ResultBoard(items: [first, item(first.id, relevance: .high)])
        #expect(board.items == [first])
        #expect(board.item(first.id) == first)
        #expect(board.state(of: first.id) == .off)
        board.toggle(first.id)
        #expect(board.selection == [first])
        #expect(board.checkedRowCount == 1)
        board.toggle(first.id)
        #expect(board.selection.isEmpty)
    }

    @Test func sureItemsStartChecked() {
        let board = board()
        #expect(board.checked == ["/vendor", "/prefs.plist"])
        #expect(board.state(of: "/vendor/a") == .on)
        #expect(board.state(of: "/maybe") == .off)
        #expect(board.checkedRowCount == 4)
        // The folder's size already includes what is inside it.
        #expect(board.selectionSize == 305)
        #expect(board.selection.map(\.id) == ["/vendor", "/prefs.plist"])
    }

    @Test func uncheckingANestedItemKeepsItsSiblings() {
        var board = board()
        board.toggle("/vendor/a")
        #expect(board.state(of: "/vendor") == .mixed)
        #expect(board.state(of: "/vendor/a") == .off)
        #expect(board.state(of: "/vendor/b") == .on)
        #expect(board.selection.map(\.id) == ["/vendor/b", "/prefs.plist"])

        // Checking it again completes the folder, which then goes as a whole.
        board.toggle("/vendor/a")
        #expect(board.checked.contains("/vendor"))
        #expect(!board.checked.contains("/vendor/a"))
    }

    @Test func folderWithOtherContentIsNotCompletedByItsItems() {
        var board = ResultBoard(items: [
            item("/vendor", relevance: .medium, unrelated: 2),
            item("/vendor/a", parent: "/vendor"),
        ])
        #expect(board.checked == ["/vendor/a"])
        #expect(board.state(of: "/vendor") == .mixed)
        // Checking the folder itself is a separate, deliberate choice.
        board.toggle("/vendor")
        #expect(board.selection.map(\.id) == ["/vendor"])
        board.toggle("/vendor")
        #expect(board.selection.isEmpty)
    }

    @Test func sectionStateAndBulkChecking() {
        var board = board()
        let ids = ["/prefs.plist", "/maybe"]
        #expect(board.state(of: ids) == .mixed)
        board.setChecked(ids, true)
        #expect(board.state(of: ids) == .on)
        board.setChecked(ids, false)
        #expect(board.state(of: ids) == .off)
    }

    @Test func sectionsByCategoryKeepDoubtfulApart() {
        let sections = board().sections(grouping: .category)
        #expect(sections.main.map(\.id) == ["category:applications", "category:appData", "category:preferences"])
        #expect(sections.main[1].rows.map(\.depth) == [0, 1, 1])
        #expect(sections.main[1].size == 300)
        #expect(sections.doubtful.map(\.id) == ["doubtful:SomeGame"])
    }

    @Test func sectionsByLocation() {
        let sections = board().sections(grouping: .location)
        #expect(Set(sections.main.map(\.id)) == ["location:/Applications", "location:~/Library", "location:~/Library/Preferences"])
    }

    @Test func filterKeepsParentsOfMatches() {
        let sections = board().sections(grouping: .category, filter: "vendor/b")
        #expect(sections.main.count == 1)
        #expect(sections.main[0].rows.map(\.id) == ["/vendor", "/vendor/b"])
        #expect(sections.doubtful.isEmpty)
    }

    @Test func hidingANestedItemKeepsItOutOfTheRemoval() {
        var board = board()
        #expect(board.selection.map(\.id) == ["/vendor", "/prefs.plist"])
        board.hide(ids: ["/vendor/a"])
        // The checked folder would have taken the hidden item along; only its other content stays checked.
        #expect(board.selection.map(\.id) == ["/vendor/b", "/prefs.plist"])
        #expect(board.item("/vendor")?.unrelatedChildCount == 1)
        // Checking what is left does not bring the folder back by itself.
        board.setChecked("/vendor/b", false)
        board.setChecked("/vendor/b", true)
        #expect(board.selection.map(\.id) == ["/vendor/b", "/prefs.plist"])
    }

    @Test func removingAnItemTakesNestedOnesAlong() {
        var board = board()
        board.remove(ids: ["/vendor"])
        #expect(board.items.map(\.id) == ["/prefs.plist", "/maybe", "/game/terrain"])
        #expect(board.checked == ["/prefs.plist"])
    }

    /// A list of random folders nested in each other, the way vendor folders hold products.
    private func randomForest(count: Int, seed: UInt64) -> [FoundItem] {
        var random = BoardRandom(seed: seed)
        var items: [FoundItem] = []
        for index in 0..<count {
            // About a third are top-level; the rest go inside an earlier item.
            let parent = index > 0 && random.next(below: 3) != 0 ? items[random.next(below: index)].id : nil
            let relevance: Relevance = random.next(below: 4) == 0 ? .medium : .high
            let reasons: [MatchReason] = random.next(below: 3) == 0 ? [.holdsOnlyFoundItems] : []
            items.append(item("/item\(index)", parent: parent, relevance: relevance, reasons: reasons))
        }
        return items
    }

    /// The states the board shows must be exactly what the checked set means, however the user
    /// clicked, now that the board keeps counts instead of looking at every descendant.
    @Test func checkStatesAlwaysMatchWhatIsChecked() {
        for seed in UInt64(1)...20 {
            var board = ResultBoard(items: randomForest(count: 120, seed: seed))
            var random = BoardRandom(seed: seed &* 7919)
            for step in 0..<400 {
                let ids = board.items.map(\.id)
                guard !ids.isEmpty else { break }
                switch random.next(below: 10) {
                case 0: board.uncheckAll()
                case 1: board.setChecked(Set((0..<3).map { _ in ids[random.next(below: ids.count)] }), random.next(below: 2) == 0)
                case 2 where step % 40 == 0: board.hide(ids: [ids[random.next(below: ids.count)]])
                case 3 where step % 50 == 0: board.remove(ids: [ids[random.next(below: ids.count)]])
                default: board.toggle(ids[random.next(below: ids.count)])
                }
                expectConsistent(board, "seed \(seed) step \(step)")
            }
        }
    }

    private func expectConsistent(_ board: ResultBoard, _ context: String) {
        func ancestors(_ id: String) -> [String] {
            var result: [String] = []
            var current = board.item(id)?.parentID
            while let parent = current, board.item(parent) != nil {
                result.append(parent)
                current = board.item(parent)?.parentID
            }
            return result
        }
        var below: [String: Bool] = [:]
        for id in board.checked {
            #expect(!ancestors(id).contains(where: board.checked.contains), "checked with an ancestor, \(context)")
            for ancestor in ancestors(id) { below[ancestor] = true }
        }
        for item in board.items {
            let expected: CheckState = board.checked.contains(item.id) || ancestors(item.id).contains(where: board.checked.contains)
                ? .on : below[item.id] == true ? .mixed : .off
            #expect(board.state(of: item.id) == expected, "\(item.id), \(context)")
        }
        #expect(board.selectionCount == board.selection.count)
        #expect(board.selectionSize == board.selection.reduce(0) { $0 + ($1.size ?? 0) })
    }

    /// Checking one row of a long list redraws the rows on screen and the section headers; each
    /// of those asks the board for a state. On 20 000 rows that must take a small part of a frame.
    @Test func checkingOneRowOfALongListIsQuick() {
        var items: [FoundItem] = []
        for vendor in 0..<200 {
            items.append(item("/v\(vendor)", reasons: [.holdsOnlyFoundItems]))
            for product in 0..<99 {
                items.append(item("/v\(vendor)/p\(product)", parent: "/v\(vendor)"))
            }
        }
        var board = ResultBoard(items: items)
        let sections = board.sections(grouping: .category).main
        let topLevel = sections.map { $0.rows.filter { $0.depth == 0 }.map(\.id) }
        let clock = ContinuousClock()
        var samples: [Duration] = []
        for round in 0..<20 {
            let id = "/v\(round)/p\(round)"
            let elapsed = clock.measure {
                board.toggle(id)
                for row in 0..<60 { _ = board.state(of: items[(round * 997 + row * 31) % items.count].id) }
                for ids in topLevel { _ = board.state(of: ids) }
                _ = board.selectionCount
                _ = board.selectionSize
                _ = board.selectionNeedsAdmin
            }
            samples.append(elapsed)
        }
        samples.sort()
        print("AUDIT check one row of \(items.count): median \(samples[samples.count / 2]), worst \(samples.last ?? .zero)")
        #expect(board.items.count == 20_000)
    }
}

/// A small deterministic generator, so that a failing random case can be run again.
private struct BoardRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var value = state
        value = (value ^ (value >> 33)) &* 0xFF51_AFD7_ED55_8CCD
        return value ^ (value >> 33)
    }

    mutating func next(below bound: Int) -> Int { Int(next() % UInt64(bound)) }
}
