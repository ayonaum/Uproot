import Foundation

/// Paths compared as text, the way the file system compares them.
///
/// A check that compares strings must give the same answer for every spelling of a path:
/// "~/Library/Preferences/", "~/Library//Preferences", "~/Library/./Preferences" and
/// "~/library/preferences" are one folder on APFS, which ignores case by default.
enum PathText {
    /// "/a//b/./c/" becomes "/a/b/c".
    ///
    /// Nil for a path that is not absolute or that climbs with "..": what such a path names
    /// depends on links along the way, so its text cannot be judged and the caller must refuse it.
    static func normalized(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { return nil }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    /// A key under which two spellings of one path on APFS compare equal: case and Unicode
    /// normalization are ignored, as the file system ignores them. Pass a normalized path.
    static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// The normalized key of `path`, or nil when `path` cannot be judged; see `normalized`.
    static func normalizedKey(_ path: String) -> String? {
        normalized(path).map(key)
    }
}
