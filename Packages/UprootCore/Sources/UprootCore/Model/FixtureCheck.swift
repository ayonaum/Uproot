import Foundation

/// Checks the disk selected for a fixture run before the app can remove anything unattended.
public enum FixtureCheck {
    /// The first condition that prevents the folder from being used as a fixture.
    public enum Problem: Sendable, Equatable {
        case invalidRoot
        case systemVolume
        case unknownHome
        case containsHome
        case invalidMarker
        case invalidTester
    }

    /// Resolve aliases such as /tmp before comparing the root with real system locations.
    public static func problem(at path: String) -> Problem? {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let root = resolved(path), root != "/" else {
            return .invalidRoot
        }
        let key = PathText.key(root)
        let data = PathText.key("/System/Volumes/Data")
        guard key != data else { return .systemVolume }

        // HOME can be overridden at launch. Only the account record identifies the real home.
        let uid = getuid()
        guard let directory = getpwuid(uid)?.pointee.pw_dir,
              let home = resolved(String(cString: directory)) else { return .unknownHome }
        let homeKey = PathText.key(home)
        // On the startup disk /Users can also be reached through the Data volume.
        let candidate = key.hasPrefix(data + "/") ? String(key.dropFirst(data.count)) : key
        guard candidate != homeKey, !homeKey.hasPrefix(candidate + "/") else { return .containsHome }

        var info = stat()
        guard lstat(root + "/.uproot-fixture", &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == uid else { return .invalidMarker }
        // Checking only the last component would still allow Users itself to be a link.
        for folder in [root + "/Users", root + "/Users/tester"] {
            guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return .invalidTester }
        }
        return nil
    }

    private static func resolved(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
