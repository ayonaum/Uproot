import Foundation
import UprootCore

// A read-only command-line front end to the scanner, for checking what a search finds
// without opening the app. It never deletes anything.
//
//   uproot-scan Terrain "Terrain FX" --vendor "Waves Crate" [--exclude word] [--inside-bundles] [--all]
//   uproot-scan --files invoice

var products: [String] = []
var vendors: [String] = []
var excludes: [String] = []
var options = ScanOptions()
var showLow = false
var target = SearchTarget.program

var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    switch argument {
    case "--vendor", "-v": if !arguments.isEmpty { vendors.append(arguments.removeFirst()) }
    case "--exclude", "-x": if !arguments.isEmpty { excludes.append(arguments.removeFirst()) }
    case "--inside-bundles": options.searchInsideBundles = true
    case "--external": options.includeExternalVolumes = true
    case "--all": showLow = true
    case "--files": target = .files
    case "--help", "-h":
        print("usage: uproot-scan <name>... [--vendor <company>]... [--exclude <text>]... [--files] [--inside-bundles] [--external] [--all]")
        exit(0)
    default: products.append(argument)
    }
}

let query = SearchQuery(target: target, products: products, vendors: vendors, excludes: excludes, options: options)
guard query.hasSearchableTerms else {
    FileHandle.standardError.write(Data("uproot-scan: give at least one name of two or more characters\n".utf8))
    exit(2)
}

let result = await Scanner().scan(query)
let formatter = ByteCountFormatter()
formatter.countStyle = .file

func mark(_ relevance: Relevance) -> String {
    switch relevance {
    case .high: "[x]"
    case .medium: "[ ]"
    case .low: " ? "
    }
}

/// A name containing a newline must not start another result row in the scan report.
func escaped(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 0x5C: result += "\\\\"
        case 0x0A: result += "\\n"
        case 0x0D: result += "\\r"
        case 0x09: result += "\\t"
        case 0...0x1F, 0x7F...0x9F, 0x2028, 0x2029:
            result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result
}

var category: ItemCategory?
for item in result.items where showLow || item.relevance > .low {
    if item.category != category {
        category = item.category
        print("\n== \(item.category.rawValue)")
    }
    let indent = item.parentID == nil ? "" : "    "
    let admin = item.needsAdmin ? " (admin)" : ""
    let extra = item.unrelatedChildCount > 0 ? " (+\(item.unrelatedChildCount) unrelated inside)" : ""
    let reasons = item.reasons.map { String(describing: $0) }.joined(separator: "; ")
    print("\(indent)\(mark(item.relevance)) \(escaped(item.path))\(admin)\(extra)")
    print("\(indent)      \(escaped(reasons))")
}

let low = result.items.filter { $0.relevance == .low }.count
print("\n\(result.items.count - low) items, \(low) doubtful\(showLow ? "" : " (hidden; pass --all)")")
print("scanned \(result.entriesScanned) entries in \(String(format: "%.2f", result.duration)) s")
if !result.identifiers.isEmpty {
    print("bundle identifiers: \(result.identifiers.map(escaped).joined(separator: ", "))")
}
if result.unreadableCount > 0 {
    let sample = result.unreadableSample.prefix(3).map(escaped).joined(separator: ", ")
    print("could not read \(result.unreadableCount) folders, e.g. \(sample)")
}
