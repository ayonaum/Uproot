import Foundation

/// How a position in a folded name relates to the words of the original name.
enum Boundary {
    /// Inside a word.
    static let none: UInt8 = 0
    /// A camelCase hump or a switch between letters and digits.
    static let soft: UInt8 = 1
    /// Just after a separator such as a space, dash or underscore.
    static let hard: UInt8 = 2
    /// The start of the name, or just after a dot.
    static let component: UInt8 = 3
}

/// A file name reduced to what matters for matching: lowercase letters and digits,
/// plus a record of where each word of the original name began.
///
/// "Safe_Exam Browser-3.7.dmg" folds to "safeexambrowser37dmg", so one search term finds
/// every spelling of a product name, however an installer chose to separate the words.
struct FoldedName: Sendable, Equatable {
    /// Lowercased letters and digits as UTF-8.
    var bytes: [UInt8] = []
    /// One `Boundary` value per byte of `bytes`.
    var boundaries: [UInt8] = []
    /// Folded length of the name without its extension; equals `bytes.count` when there is none.
    var stemLength = 0
    /// True for names shaped like "com.vendor.product" or "TEAMID1234.group.name".
    var isReverseDNS = false

    /// The boundary just past `index`, treating the end of the name as a component boundary.
    func boundary(endingAt index: Int) -> UInt8 {
        index >= bytes.count ? Boundary.component : boundaries[index]
    }

    /// Number of words in the name.
    var wordCount: Int {
        boundaries.reduce(0) { $0 + ($1 == Boundary.none ? 0 : 1) }
    }
}

enum NameFolding {
    private static let reverseDNSPrefixes: Set<String> = [
        "com", "org", "net", "io", "app", "ai", "co", "us", "uk", "de", "fr", "ru", "jp", "me", "dev",
        "edu", "gov", "info", "tv", "fm", "ch", "se", "nl", "it", "es", "ca", "au", "eu", "cc", "at",
        "be", "pl", "cz", "no", "fi", "dk", "kr", "cn", "in", "br", "xyz", "tech", "software", "studio",
        "group", "systems", "digital", "audio", "tools", "ua",
    ]

    private enum CharClass { case lower, upper, digit, other }

    /// Each supported scalar indexes a slice of one byte buffer. An empty slice drops a separator,
    /// while a missing slice means that the name needs normalization.
    private struct ScalarTable: Sendable {
        private let slices: [Range<Int>?]
        private let bytes: [UInt8]

        init() {
            let ranges = [0x0080...0x024F, 0x0370...0x06FF, 0x1E00...0x1EFF, 0x3040...0x30FF,
                          0x4E00...0x9FFF, 0xAC00...0xD7A3, 0xFF01...0xFF5E]
            var slices = [Range<Int>?](repeating: nil, count: 0x10000)
            var bytes = [UInt8]()
            for range in ranges {
                for value in range {
                    guard let scalar = Unicode.Scalar(value), Self.isSafe(scalar) else { continue }
                    let start = bytes.count
                    if classify(scalar) != .other { appendFolded(scalar, to: &bytes) }
                    slices[value] = start..<bytes.count
                }
            }
            self.slices = slices
            self.bytes = bytes
        }

        /// A scalar must survive NFC on its own and never compose with the preceding scalar.
        private static func isSafe(_ scalar: Unicode.Scalar) -> Bool {
            let properties = scalar.properties
            guard properties.canonicalCombiningClass == .notReordered, !properties.isEmoji else { return false }
            // In the BMP, even a class-zero mark or a Hangul vowel or trailing jamo can finish a composition.
            switch properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark, .unassigned: return false
            default: break
            }
            switch scalar.value {
            case 0x1161...0x1175, 0x11A8...0x11C2: return false
            default: break
            }
            // String equality would accept canonically equivalent spellings with different bytes.
            let text = String(scalar)
            return text.precomposedStringWithCanonicalMapping.utf8.elementsEqual(text.utf8)
        }

        /// Appends the original fold, including expansions such as "ß" to "ss".
        @inline(__always)
        func append(_ value: Int, to output: inout [UInt8]) -> Bool {
            guard value < slices.count, let slice = slices[value] else { return false }
            for index in slice { output.append(bytes[index]) }
            return true
        }
    }

    private static let table = ScalarTable()

    /// Folds a file name. Case, accents and separators are dropped; word starts are kept.
    static func fold(_ name: String) -> FoldedName {
        let scalars = Array(name.precomposedStringWithCanonicalMapping.unicodeScalars)
        var out = FoldedName()
        out.bytes.reserveCapacity(scalars.count)
        out.boundaries.reserveCapacity(scalars.count)

        var lastDot: (scalarIndex: Int, foldedCount: Int)?
        var previous: CharClass = .other
        var previousWasDot = false
        var emittedAny = false

        for (index, scalar) in scalars.enumerated() {
            let cls = classify(scalar)
            guard cls != .other else {
                if scalar == "." { lastDot = (index, out.bytes.count) }
                previousWasDot = scalar == "."
                previous = .other
                continue
            }

            let boundary: UInt8
            if !emittedAny || previousWasDot {
                boundary = Boundary.component
            } else if previous == .other {
                boundary = Boundary.hard
            } else if previous == .lower && cls == .upper {
                boundary = Boundary.soft
            } else if previous == .upper && cls == .upper && index + 1 < scalars.count
                        && classify(scalars[index + 1]) == .lower {
                // "SEBConfig": the last capital of a run starts the next word.
                boundary = Boundary.soft
            } else if (previous == .digit) != (cls == .digit) {
                boundary = Boundary.soft
            } else {
                boundary = Boundary.none
            }

            let before = out.bytes.count
            if scalar.isASCII || !table.append(Int(scalar.value), to: &out.bytes) {
                appendFolded(scalar, to: &out.bytes)
            }
            for offset in 0..<(out.bytes.count - before) {
                out.boundaries.append(offset == 0 ? boundary : Boundary.none)
            }
            emittedAny = true
            previous = cls
            previousWasDot = false
        }

        out.stemLength = out.bytes.count
        if let lastDot, lastDot.scalarIndex > 0, isPlausibleExtension(scalars[(lastDot.scalarIndex + 1)...]) {
            out.stemLength = lastDot.foldedCount
        }
        out.isReverseDNS = looksLikeReverseDNS(name)
        return out
    }

    /// Lowercases ASCII letters and keeps digits, writing into `output`.
    /// Returns false at the first non-ASCII byte.
    @inline(__always)
    static func squashASCII(_ name: UnsafeBufferPointer<UInt8>, into output: inout [UInt8]) -> Bool {
        output.removeAll(keepingCapacity: true)
        for byte in name {
            guard byte < 0x80 else { return false }
            appendASCII(byte, to: &output)
        }
        return true
    }

    @inline(__always)
    private static func appendASCII(_ byte: UInt8, to output: inout [UInt8]) {
        switch byte {
        case 0x30...0x39, 0x61...0x7A: output.append(byte)
        case 0x41...0x5A: output.append(byte | 0x20)
        default: break
        }
    }

    /// Produces exactly the bytes of `fold` when every scalar is safe to fold independently.
    /// Invalid UTF-8 and unsupported scalars both require the caller to decode the original name.
    static func squashUTF8(_ name: UnsafeBufferPointer<UInt8>, into output: inout [UInt8]) -> Bool {
        output.removeAll(keepingCapacity: true)
        var index = 0
        while index < name.count {
            let first = name[index]
            index += 1
            let value: Int
            switch first {
            case 0x00...0x7F:
                appendASCII(first, to: &output)
                continue
            case 0xC2...0xDF:
                guard index < name.count, name[index] & 0xC0 == 0x80 else { return false }
                value = Int(first & 0x1F) << 6 | Int(name[index] & 0x3F)
                index += 1
            case 0xE0...0xEF:
                guard index + 1 < name.count else { return false }
                let second = name[index]
                let third = name[index + 1]
                guard second & 0xC0 == 0x80, third & 0xC0 == 0x80 else { return false }
                value = Int(first & 0x0F) << 12 | Int(second & 0x3F) << 6 | Int(third & 0x3F)
                guard value >= 0x800, !(0xD800...0xDFFF).contains(value) else { return false }
                index += 2
            default:
                // Four-byte scalars are all outside the table.
                return false
            }
            guard table.append(value, to: &output) else { return false }
        }
        return true
    }

    private static func classify(_ scalar: Unicode.Scalar) -> CharClass {
        if scalar.isASCII {
            switch scalar.value {
            case 0x30...0x39: return .digit
            case 0x41...0x5A: return .upper
            case 0x61...0x7A: return .lower
            default: return .other
            }
        }
        let properties = scalar.properties
        if properties.numericType != nil { return .digit }
        if properties.isUppercase { return .upper }
        if properties.isAlphabetic { return .lower }
        return .other
    }

    private static func appendFolded(_ scalar: Unicode.Scalar, to bytes: inout [UInt8]) {
        if scalar.isASCII {
            let value = UInt8(scalar.value)
            bytes.append((0x41...0x5A).contains(value) ? value | 0x20 : value)
            return
        }
        let folded = String(scalar).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        bytes.append(contentsOf: folded.utf8)
    }

    private static func isPlausibleExtension(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
        guard (1...12).contains(scalars.count) else { return false }
        var hasLetter = false
        for scalar in scalars {
            switch scalar.value {
            case 0x30...0x39: break
            case 0x41...0x5A, 0x61...0x7A: hasLetter = true
            default: return false
            }
        }
        return hasLetter
    }

    private static func looksLikeReverseDNS(_ name: String) -> Bool {
        guard !name.contains(" ") else { return false }
        let components = name.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count >= 3, let first = components.first, !first.isEmpty else { return false }
        if reverseDNSPrefixes.contains(first.lowercased()) { return true }
        // Team-prefixed identifiers: "UBF8T346G9.com.vendor.app".
        let isTeamID = first.count == 10 && first.allSatisfy { $0.isASCII && ($0.isNumber || $0.isUppercase) }
        return isTeamID
    }
}
