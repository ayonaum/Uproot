import Darwin

/// The app can open straight into a search or run against a test disk.
///
///     --name <text>     a program or file name; may be repeated
///     --files           search for files by name instead of for a program
///     --vendor <text>   a company name; may be repeated
///     --scan            start searching at once
///     --fixture <path>  use an absolute root marked by make-fixture.sh and its real Users/tester directory
///     --show <what>     open "confirm", "history", "options" or "doubtful" once ready
///     --filter <text>   start with the result list filtered
///     --window <WxH>    open the window at this size, in points
///     --remove          with --fixture and --scan only, remove the initial scan's selection once
///     -removalMode permanent    start in permanent mode for this launch only
///
/// The app reads `-removalMode` separately from the argument domain of `UserDefaults`.
public struct LaunchArguments: Sendable, Equatable {
    public private(set) var target = SearchTarget.program
    public private(set) var products: [String] = []
    public private(set) var vendors: [String] = []
    public private(set) var startScan = false
    /// Only an absent flag gives nil. The app must check any other value with `FixtureCheck`.
    public private(set) var fixtureRoot: String?
    public private(set) var show: String?
    public private(set) var filter: String?
    public private(set) var windowSize: WindowSize?
    /// The app may honor this request only after the first automatic scan of a verified fixture.
    public private(set) var removeAfterScan = false

    /// Pass the arguments after the executable name.
    public init(arguments: [String]) {
        var remaining = arguments.makeIterator()
        while let argument = remaining.next() {
            switch argument {
            case "--name": if let name = remaining.next() { products.append(name) }
            case "--vendor": if let vendor = remaining.next() { vendors.append(vendor) }
            case "--files": target = .files
            case "--scan": startScan = true
            case "--fixture":
                // A missing value must fail the fixture check instead of selecting the real disk.
                let path = remaining.next() ?? ""
                guard path.hasPrefix("/") else {
                    fixtureRoot = path
                    continue
                }
                // The same disk can be reached through both "/tmp/x" and "/private/tmp/x".
                fixtureRoot = realpath(path, nil).map { resolved in
                    defer { free(resolved) }
                    return String(cString: resolved)
                } ?? path
            case "--show": show = remaining.next()
            case "--filter": filter = remaining.next()
            case "--window":
                // As in the app, only numeric components count toward the two dimensions.
                let parts = (remaining.next() ?? "").split(separator: "x").compactMap { Double($0) }
                if parts.count == 2, parts.allSatisfy({ (200...10_000).contains($0) }) {
                    windowSize = WindowSize(width: parts[0], height: parts[1])
                }
            case "--remove": removeAfterScan = true
            default: break
            }
        }
    }
}

/// The requested window dimensions are in points.
public struct WindowSize: Sendable, Equatable {
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}
