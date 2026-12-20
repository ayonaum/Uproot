import Foundation

/// Where a path sits relative to the standard folders of macOS.
struct Placement: Sendable, Equatable {
    var category: ItemCategory
    /// The standard folder, shortened for display: "~/Library/Application Support".
    var locationTitle: String
    /// Levels below that folder; 1 is a direct child.
    var depth: Int
    /// The folder directly under the standard location when the item is deeper than that.
    var owner: String?
    /// The item is in a slot where software gets installed, such as a direct child of Preferences.
    var installSlot: Bool
    /// One level below an install slot, the usual "Vendor/Product" layout.
    var nearInstallSlot: Bool
    /// The item is among the user's own documents and downloads.
    var personal: Bool
    /// A direct child of /Library or ~/Library. Vendors put their folders there, and so does
    /// macOS, under plain names such as "Ruby" or "Bluetooth" that no table lists in full. The
    /// name alone is not enough to preselect such an item, or a program called "Bluetooth" would
    /// take the machine's pairings with it.
    var needsCorroboration = false
}

/// Maps paths onto the standard layout of a Mac.
struct PlacementResolver: Sendable {
    private struct Rule: Sendable {
        var base: String
        var category: ItemCategory
        /// Items at this depth or above are in an install slot. Zero: never.
        var installDepth: Int
        /// Subfolders that do not count as a level, such as Preferences/ByHost.
        var transparent: Set<String> = []
        var personal = false
    }

    let environment: ScanEnvironment
    /// Rules by base path, so the longest matching base wins.
    private let rules: [String: Rule]
    private let hostDataBases: [String]
    /// The two Library folders; see `Placement.needsCorroboration`.
    private let libraryBases: Set<String>
    /// Folders that hold Wine bottles, each bottle a folder with "drive_c" inside.
    private let bottleFolders: [String]
    /// See `isProtected`. Kept as `PathText` keys, so that any spelling of these paths matches.
    private let protectedKeys: Set<String>
    /// Folders protected with everything inside them: the data of the built-in apps.
    private let protectedTreeKeys: Set<String>
    private let rootKey: String
    private let homeKey: String

    /// Folders of the layout of macOS directly in /Library that other software may still leave a
    /// file in: gems in Ruby, sign-in plug-ins in Security, colour profiles in ColorSync. The
    /// folder is protected and the walk looks inside, but nothing in it is an install slot.
    /// Folders only Apple writes to are in `ScanLayout.systemData` instead.
    static let sharedSystemFolders = [
        "ColorSync", "Colors", "Desktop Pictures", "Dictionaries", "DirectoryServices", "Documentation",
        "GPUBundles", "Mail", "Modem Scripts", "OpenDirectory", "PDF Services", "Perl", "Python", "Ruby",
        "Sandbox", "Security", "Server", "Spelling", "SystemProfiler", "WebServer",
    ]
    /// The same for ~/Library: what the user keeps there is theirs, not a program's leftover.
    static let sharedUserFolders = [
        "Colors", "Dictionaries", "Favorites", "FontCollections", "PDF Services", "Saved Searches", "Spelling",
    ]

    init(environment env: ScanEnvironment) {
        self.environment = env
        var rules: [String: Rule] = [:]
        func add(_ base: String, _ category: ItemCategory, depth: Int, transparent: Set<String> = [], personal: Bool = false) {
            rules[base] = Rule(base: base, category: category, installDepth: depth, transparent: transparent, personal: personal)
        }

        let home = env.home
        for library in [home + "/Library", env.sys("/Library")] {
            add(library, .appData, depth: 1)
            add(library + "/Application Support", .appData, depth: 1)
            add(library + "/Application Support/CrashReporter", .logs, depth: 1)
            add(library + "/Application Support/Avid/Audio/Plug-Ins", .audioPlugins, depth: 2)
            add(library + "/Application Support/Avid/Audio/Plug-Ins (Unused)", .audioPlugins, depth: 2)
            add(library + "/Application Support/Digidesign/Plug-Ins", .audioPlugins, depth: 2)
            add(library + "/Audio", .audioPlugins, depth: 2)
            add(library + "/Audio/Plug-Ins", .audioPlugins, depth: 1)
            for format in ["Components", "VST", "VST3", "CLAP", "HAL", "MAS", "LV2", "AAX", "Driver"] {
                add(library + "/Audio/Plug-Ins/" + format, .audioPlugins, depth: 2)
            }
            for folder in ["Presets", "MIDI Drivers", "MIDI Devices", "MIDI Patch Names", "Sounds",
                           "Impulse Responses", "Apple Loops", "Sysex Librarian", "Plug-In Settings"] {
                add(library + "/Audio/" + folder, .audioPlugins, depth: 2)
            }
            add(library + "/Preferences", .preferences, depth: 1, transparent: ["ByHost"])
            for folder in ["Caches", "HTTPStorages", "WebKit", "Saved Application State", "Cookies", "Autosave Information"] {
                add(library + "/" + folder, .caches, depth: 1)
            }
            add(library + "/Logs", .logs, depth: 1, transparent: ["DiagnosticReports", "CrashReporter"])
            for folder in ["Containers", "Group Containers", "Application Scripts", "Daemon Containers"] {
                add(library + "/" + folder, .containers, depth: 1)
            }
            for folder in ["LaunchAgents", "LaunchDaemons", "PrivilegedHelperTools", "StartupItems"] {
                add(library + "/" + folder, .launchItems, depth: 1)
            }
            for folder in ["Extensions", "SystemExtensions", "DriverExtensions", "PreferencePanes", "QuickLook",
                           "Spotlight", "Internet Plug-Ins", "Screen Savers", "Services", "Input Methods",
                           "Keyboard Layouts", "ColorPickers", "Components", "Contextual Menu Items", "Frameworks",
                           "Filesystems", "Scripts", "ScriptingAdditions", "Address Book Plug-Ins", "Workflows",
                           "Automator", "Fonts", "Sounds", "Printers", "Image Capture", "Plug-Ins", "Compositions",
                           "Video", "CoreMediaIO", "Graphics", "Java", "Widgets", "Speech"] {
                add(library + "/" + folder, .extensions, depth: 1)
            }
            // Passwords and certificates are the user's own, like documents: shown, never preselected.
            add(library + "/Keychains", .personalFiles, depth: 0, personal: true)
            add(library + "/Receipts", .receipts, depth: 1)
            add(library + "/Mobile Documents", .personalFiles, depth: 0, personal: true)
            add(library + "/CloudStorage", .personalFiles, depth: 0, personal: true)
        }
        for folder in Self.sharedSystemFolders {
            add(env.sys("/Library/" + folder), .appData, depth: 0)
        }
        for folder in Self.sharedUserFolders {
            add(home + "/Library/" + folder, .appData, depth: 0)
        }

        for applications in [env.sys("/Applications"), home + "/Applications"] {
            add(applications, .applications, depth: 2)
        }
        add(home + "/Applications/CrossOver", .windows, depth: 1)
        add(env.sys("/Users/Shared"), .appData, depth: 1)

        add(home, .personalFiles, depth: 0, personal: true)
        for folder in ["Desktop", "Documents", "Movies", "Music", "Pictures", "Public"] {
            add(home + "/" + folder, .personalFiles, depth: 0, personal: true)
        }
        add(home + "/Downloads", .installers, depth: 0, personal: true)
        for folder in [".config", ".local/share", ".local/state", ".local/bin", ".cache", "bin"] {
            add(home + "/" + folder, .commandLine, depth: 1)
        }
        add(home + "/Music/Audio Music Apps/Plug-In Settings", .hostData, depth: 1)

        for prefix in [env.sys("/usr/local"), env.sys("/opt/homebrew")] {
            add(prefix, .commandLine, depth: 1)
            for folder in ["bin", "sbin", "lib", "libexec", "share", "include", "etc", "opt", "var", "Cellar", "Caskroom", "Frameworks"] {
                add(prefix + "/" + folder, .commandLine, depth: 1)
            }
        }
        add(env.sys("/opt"), .commandLine, depth: 1)
        // Under /etc and /var the system's own files carry the plainest names there are: "hosts",
        // "sudo", "vm". A name alone never marks one of them as a program's. Only the folders
        // that exist for other software to drop a file into are install slots.
        add(env.sys("/private/etc"), .commandLine, depth: 0)
        for folder in ["sudoers.d", "paths.d", "manpaths.d"] {
            add(env.sys("/private/etc/" + folder), .commandLine, depth: 1)
        }
        add(env.sys("/private/var"), .other, depth: 0)
        add(env.sys("/private/var/db"), .other, depth: 0)
        add(env.sys("/private/var/log"), .logs, depth: 1)
        add(env.sys("/private/var/tmp"), .caches, depth: 1)
        add(env.sys("/private/tmp"), .caches, depth: 1)
        if let temp = env.userTemp { add(temp, .caches, depth: 1) }
        if let cache = env.userCache { add(cache, .caches, depth: 1) }

        self.rules = rules
        // Plug-in databases that hosts keep per plug-in; a name there is the plug-in, however deep.
        self.hostDataBases = [
            home + "/Documents/Image-Line/FL Studio/Presets/Plugin database",
            home + "/Documents/Image-Line/FL Studio/Presets/Plugin presets",
        ]
        self.libraryBases = [home + "/Library", env.sys("/Library")]
        self.bottleFolders = [
            home + "/Library/Application Support/CrossOver/Bottles",
            home + "/Library/Application Support/CrossOver Games/Bottles",
            home + "/Library/Containers/com.isaacmarovitz.Whisky/Bottles",
        ]

        // Every folder the rules are anchored on is a standard one, bar two that belong to a
        // single program and go when it goes.
        var protected = Set(rules.keys)
        protected.subtract([env.sys("/opt/homebrew"), home + "/Applications/CrossOver"])
        protected.formUnion(hostDataBases)
        let systemData = ScanLayout.systemData(environment: env)
        protected.formUnion(systemData)
        protected.formUnion([
            env.sys("/Applications/Utilities"),
            env.sys("/Library/Developer"), home + "/Library/Developer",
            // Shared by the AAX plug-ins of every vendor.
            env.sys("/Library/Application Support/Avid"), env.sys("/Library/Application Support/Avid/Audio"),
            env.sys("/Library/Application Support/Digidesign"),
        ])
        // The subfolders a rule looks through are as standard as the rule's own folder:
        // a search for "ByHost" must not offer every app's per-machine settings.
        for rule in rules.values {
            protected.formUnion(rule.transparent.map { rule.base + "/" + $0 })
        }
        self.protectedKeys = Set(protected.map { PathText.normalizedKey($0) ?? PathText.key($0) })
        self.protectedTreeKeys = Set(systemData.map { PathText.normalizedKey($0) ?? PathText.key($0) })
        self.rootKey = env.systemRoot.isEmpty ? "" : PathText.normalizedKey(env.systemRoot) ?? PathText.key(env.systemRoot)
        self.homeKey = PathText.normalizedKey(env.home) ?? PathText.key(env.home)
    }

    /// True for the standard folders the rules are anchored on.
    func isRuleBase(_ path: String) -> Bool { rules[path] != nil }

    /// True for the folders macOS is laid out in, the ones many programs share and the ones its
    /// built-in apps keep the user's data in.
    ///
    /// None of them is the leftover of one program, however a search is spelled: "Preferences",
    /// "Audio" or "VST3" as a search word must find what is in the folder, not the folder. The
    /// scan does not offer them and the remover refuses them.
    func isProtected(_ path: String) -> Bool {
        // The same folder written another way must get the same answer, or "Preferences/",
        // "Library//Preferences" and "library/preferences" would each pass where "Preferences"
        // is refused. A path that climbs with ".." or is not absolute cannot be judged: refused.
        guard let key = PathText.normalizedKey(path) else { return true }
        if protectedKeys.contains(key) { return true }
        // Not on the machine being scanned: not ours to judge.
        guard key.hasPrefix(rootKey + "/") else { return true }
        // The folders the home folder sits in.
        if homeKey.hasPrefix(key + "/") { return true }
        // Inside the mail, messages and photos of the built-in apps nothing is a leftover either,
        // or a file there listed by a package or by an identifier would be offered on its own.
        var ancestor = Substring(key)
        while let slash = ancestor.lastIndex(of: "/"), slash > ancestor.startIndex {
            ancestor = ancestor[..<slash]
            if protectedTreeKeys.contains(String(ancestor)) { return true }
        }

        let parts = key.dropFirst(rootKey.count).split(separator: "/", omittingEmptySubsequences: true)
        // The disk root and what lies directly in it: "/Library", "/usr". All of "/System".
        guard let top = parts.first, parts.count > 1, top != "system" else { return true }
        // "/private/etc", "/usr/local", other people's home folders, mount points.
        if parts.count == 2, ["private", "usr", "users", "volumes"].contains(top) { return true }
        // "/private/var/db", "/private/var/vm", "/private/var/root".
        if parts.count == 3, top == "private", parts[1] == "var" { return true }
        // The system's own databases: "/private/var/db/dslocal" holds the user accounts,
        // "/private/var/db/auth.db" who may do what.
        if parts.count == 4, top == "private", parts[1] == "var", parts[2] == "db" { return true }
        return false
    }

    func resolve(path: String) -> Placement {
        if let windows = windowsPlacement(path: path) { return windows }

        for base in hostDataBases where path.hasPrefix(base + "/") {
            let depth = path.dropFirst(base.count + 1).split(separator: "/").count
            return Placement(category: .hostData, locationTitle: environment.display(base), depth: depth,
                             owner: "FL Studio", installSlot: true, nearInstallSlot: false, personal: false)
        }

        // Longest base that is a proper ancestor of the path.
        var prefix = path
        while let slash = prefix.lastIndex(of: "/") {
            prefix = String(prefix[..<slash])
            guard !prefix.isEmpty, let rule = rules[prefix] else { continue }
            return placement(for: path, under: rule)
        }
        let parent = (path as NSString).deletingLastPathComponent
        return Placement(category: .other, locationTitle: environment.display(parent), depth: 1, owner: nil,
                         installSlot: false, nearInstallSlot: false, personal: false)
    }

    private func placement(for path: String, under rule: Rule) -> Placement {
        var relative = path.dropFirst(rule.base.count + 1).split(separator: "/").map(String.init)
        var title = environment.display(rule.base)
        while relative.count > 1, let first = relative.first, rule.transparent.contains(first) {
            title += "/" + first
            relative.removeFirst()
        }
        let depth = relative.count
        var owner = depth > 1 ? relative[0] : nil
        var category = rule.category
        var personal = rule.personal
        var installDepth = rule.installDepth

        if rule.base == environment.home, let first = relative.first {
            // Hidden folders in the home directory belong to command-line tools, not to the user's documents.
            if first.hasPrefix(".") {
                category = .commandLine
                personal = false
                installDepth = 1
            }
        }
        if personal, category == .personalFiles, let ext = Bundles.pathExtension(of: relative.last ?? ""),
           ScanLayout.installerExtensions.contains(ext) {
            category = .installers
        }
        if let game = steamGame(in: relative) { owner = game }

        return Placement(category: category, locationTitle: title, depth: depth, owner: owner,
                         installSlot: installDepth > 0 && depth <= installDepth,
                         nearInstallSlot: installDepth > 0 && depth == installDepth + 1,
                         personal: personal,
                         needsCorroboration: libraryBases.contains(rule.base) && depth == 1)
    }

    /// The bottle a path lies in, and what lies below the bottle's folder, when the path is
    /// inside a bottle that CrossOver, Whisky or plain Wine made.
    ///
    /// Only those places count. A "drive_c" folder anywhere else is a copy of a Windows disk,
    /// such as the backup of an old PC in Documents, and those are the user's own files.
    private func bottle(containing path: String) -> (name: String, inside: [String])? {
        for folder in bottleFolders where path.hasPrefix(folder + "/") {
            let parts = path.dropFirst(folder.count + 1).split(separator: "/").map(String.init)
            guard let name = parts.first else { return nil }
            return (name, Array(parts.dropFirst()))
        }
        // Plain Wine keeps a prefix in a hidden folder of the home folder: ~/.wine, ~/.wine64.
        let home = environment.home + "/"
        if path.hasPrefix(home + ".wine") {
            let parts = path.dropFirst(home.count).split(separator: "/").map(String.init)
            if let name = parts.first, name.hasPrefix(".wine"), parts.count > 2, parts[1] == "drive_c" {
                return (name, Array(parts.dropFirst()))
            }
        }
        return nil
    }

    /// Wine-style prefixes (CrossOver, Whisky, plain Wine) mirror a Windows disk under "drive_c".
    private func windowsPlacement(path: String) -> Placement? {
        guard let (bottle, below) = bottle(containing: path), let top = below.first else { return nil }
        if top == "drive_c", below.count > 1 {
            let inside = Array(below.dropFirst())
            let lowered = inside.map { $0.lowercased() }
            var slotDepth: Int?   // number of leading components that form the install location

            if let first = lowered.first {
                if first == "program files" || first == "program files (x86)" || first == "programdata" {
                    slotDepth = 1
                } else if first == "users", lowered.count >= 3 {
                    if lowered.count >= 4, lowered[2] == "appdata", ["local", "locallow", "roaming"].contains(lowered[3]) {
                        slotDepth = 4
                        if let programs = lowered.firstIndex(of: "programs"), lowered.contains("start menu") {
                            slotDepth = programs + 1
                        } else if lowered.count >= 5, lowered[4] == "temp" {
                            slotDepth = 5
                        }
                    } else if ["desktop", "documents"].contains(lowered[2]) {
                        slotDepth = 3
                    }
                }
            }
            let depth = slotDepth.map { inside.count - $0 } ?? inside.count
            let slot = slotDepth != nil && depth == 1
            let near = slotDepth != nil && depth == 2
            let owner = steamGame(in: inside) ?? slotDepth.flatMap { depth > 1 ? inside[$0] : nil }
            return Placement(category: .windows, locationTitle: "Windows · \(bottle)", depth: max(depth, 1),
                             owner: owner, installSlot: slot, nearInstallSlot: near, personal: false)
        }
        // CrossOver keeps menu entries for the bottle's programs next to drive_c.
        if top == "desktopdata", below.count > 1 {
            return Placement(category: .windows, locationTitle: "Windows · \(bottle)",
                             depth: 1, owner: nil, installSlot: true, nearInstallSlot: false, personal: false)
        }
        return nil
    }

    private func steamGame(in components: [String]) -> String? {
        guard let common = components.firstIndex(of: "common"), common >= 1,
              components[common - 1].lowercased() == "steamapps", common + 2 < components.count else { return nil }
        return components[common + 1]
    }
}
