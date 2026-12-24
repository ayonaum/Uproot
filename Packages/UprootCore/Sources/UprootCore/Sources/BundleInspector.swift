import Foundation
import Security

/// Reads what a bundle says about itself.
enum BundleInspector {
    struct Info: Sendable {
        var identifier: String?
        var version: String?
    }

    /// A bundle identifier read from a found program, to search for by identifier next.
    struct FoundIdentifier: Sendable, Equatable {
        var identifier: String
        /// A part after the first is the product searched for, as "zoom" in "us.zoom.xos" or
        /// "terrain" in "com.wavescrate.terrain". Only then is what the identifier finds
        /// preselected. "com.microsoft.VSCode" for "Visual Studio Code" may be right, but the
        /// same file in a forged bundle could name anybody's files, so its finds are only shown.
        var namesProduct: Bool
    }

    static func info(atPath path: String, cache: BundleInfoCache = BundleInfoCache()) -> Info? {
        cache.info(atPath: path) { readInfo(atPath: path) }
    }

    private static func readInfo(atPath path: String) -> Info? {
        let candidates = [
            path + "/Contents/Info.plist",
            path + "/Info.plist",
            path + "/Resources/Info.plist",
            path + "/Versions/Current/Resources/Info.plist",
        ]
        for candidate in candidates {
            guard let plist = PropertyList.dictionary(atPath: candidate) else { continue }
            return Info(identifier: plist["CFBundleIdentifier"] as? String,
                        version: (plist["CFBundleShortVersionString"] as? String) ?? (plist["CFBundleVersion"] as? String))
        }
        return nil
    }

    /// Bundle identifiers of the found programs and plug-ins, to search for by identifier next.
    ///
    /// Only bundles the name match is sure about count, and only where software is installed:
    /// an identifier taken from a doubtful match, or from a "Gadget.app" anybody could leave in
    /// Downloads, would drag another program's preferences, caches and daemons into the results.
    static func identifiers(of hits: [RawHit], resolver: PlacementResolver, products: [SearchTerm],
                            cache: BundleInfoCache = BundleInfoCache()) -> [FoundIdentifier] {
        var seen = Set<String>()
        var result: [FoundIdentifier] = []
        for hit in hits where hit.isBundle && hit.foreignBundle == nil {
            guard let product = hit.evaluation.product, product.kind == .exact,
                  let ext = Bundles.pathExtension(of: hit.path), Bundles.identifiable.contains(ext) else { continue }
            let placement = resolver.resolve(path: hit.path)
            guard !placement.personal, placement.installSlot || placement.nearInstallSlot,
                  let identifier = info(atPath: hit.path, cache: cache)?.identifier, isSpecific(identifier) else { continue }
            if seen.insert(identifier.lowercased()).inserted {
                result.append(FoundIdentifier(identifier: identifier, namesProduct: names(identifier, anyOf: products)))
            }
        }
        return result.sorted { $0.identifier < $1.identifier }
    }

    /// Three parts at least, the first three of two characters or more, and not one of Apple's.
    /// Matching ignores dots, so "co.m" would read as "com" and find every "com.*" name, and
    /// "com.othervendor" every file of that vendor.
    static func isSpecific(_ identifier: String) -> Bool {
        let parts = identifier.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, !parts.contains(where: \.isEmpty), parts.prefix(3).allSatisfy({ $0.count >= 2 }) else {
            return false
        }
        return !identifier.lowercased().hasPrefix("com.apple.")
    }

    /// Whether a part of the identifier after the first matches one of the products as a word:
    /// "flstudio-audiounit" for "FL Studio", "Pro-Q" for "Pro-Q". The first part is a domain
    /// ending such as "com", never the product.
    private static func names(_ identifier: String, anyOf products: [SearchTerm]) -> Bool {
        identifier.split(separator: ".").dropFirst().contains { part in
            let folded = NameFolding.fold(String(part))
            return products.contains { (TermMatcher.match($0, in: folded)?.kind ?? .partial) >= .word }
        }
    }

    /// True when the whole identifier stands in the name between dots, as in "com.vendor.app.plist"
    /// or "group.com.vendor.app". Matching by folded letters alone would also take "com.vendorapp"
    /// for "co.mvendor.app", and "com.apple.notesfoo" for Notes.
    static func name(_ name: String, carries identifier: String) -> Bool {
        let parts = name.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        let wanted = identifier.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard !wanted.isEmpty, wanted.count <= parts.count else { return false }
        return (0...(parts.count - wanted.count)).contains { parts[$0..<($0 + wanted.count)].elementsEqual(wanted) }
    }

    /// Identifiers of the found apps that are Apple's and can be uninstalled like anyone else's:
    /// Xcode, Keynote, GarageBand. Files named after one of these are that program's leftovers.
    /// Files named after any other Apple app belong to something built into macOS.
    ///
    /// Only an app in /Applications with Apple's own signature counts. Anybody can make a
    /// "Notes.app" with Apple's identifier in ~/Applications, and it would switch off the guard
    /// on the notes of the real Notes.
    static func removableAppleIdentifiers(of hits: [RawHit], environment env: ScanEnvironment,
                                          isSignedByApple: AppleSignatureCheck,
                                          cache: BundleInfoCache = BundleInfoCache()) -> [String] {
        let applications = env.sys("/Applications") + "/"
        var result = Set<String>()
        for hit in hits where hit.isBundle && hit.foreignBundle == nil && hit.evaluation.product?.kind == .exact {
            var status = stat()
            guard hit.path.hasPrefix(applications), Bundles.pathExtension(of: hit.path) == "app",
                  lstat(hit.path, &status) == 0, !Assembler.isGuardedBySystem(status),
                  let identifier = info(atPath: hit.path, cache: cache)?.identifier?.lowercased(),
                  identifier.hasPrefix("com.apple."), identifier.split(separator: ".").count >= 3,
                  isSignedByApple(hit.path, identifier) else { continue }
            result.insert(identifier)
        }
        return result.sorted()
    }
}

/// Whether the app at a path carries Apple's signature for the identifier given, as an app
/// Apple ships for download rather than one built into macOS. The scan asks before it treats
/// an Apple app as one that can be uninstalled. Tests answer for the apps of a fixture, which
/// cannot carry Apple's signature.
typealias AppleSignatureCheck = @Sendable (_ appPath: String, _ identifier: String) -> Bool

/// Code signatures, read with the Security framework.
enum CodeSignature {
    /// Apple's team: Xcode, Keynote and GarageBand from the App Store carry it, and so do Apple's
    /// downloads such as Xcode betas. The apps built into macOS carry no team at all.
    static let appleTeam = "59GAB85EFG"

    /// Signed by Apple itself, or by Apple for the App Store. Xcode from the App Store satisfies
    /// only the second; a developer's own certificate satisfies neither.
    private static let requirement = "anchor apple or (anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9])"

    /// True for an app Apple signed for the identifier given, with Apple's team.
    ///
    /// The app's executable and Info.plist are checked against the signature; its resources are
    /// not, or checking Xcode would read gigabytes during a scan.
    static func isApplesOwnApp(atPath path: String, identifier: String) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(Self.requirement as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), requirement) == errSecSuccess
        else { return false }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let values = information as? [String: Any],
              let signedIdentifier = values[kSecCodeInfoIdentifier as String] as? String else { return false }
        // A copy of Notes.app taken out of /System is signed by Apple too, with no team. It is
        // still the built-in app, and its data must stay guarded.
        guard values[kSecCodeInfoTeamIdentifier as String] as? String == appleTeam else { return false }
        return signedIdentifier.lowercased() == identifier.lowercased()
    }
}

enum PropertyList {
    /// Property lists are small. A file of gigabytes behind the name of one is not read into memory.
    static let sizeLimit: off_t = 16 << 20

    static func dictionary(atPath path: String) -> [String: Any]? {
        // The check and the read go through one descriptor. Checking the name and then opening
        // it again would let it be swapped in between: for a pipe, which would hang the scan
        // (opening without O_NONBLOCK waits for a writer), or for a file of gigabytes.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= sizeLimit else {
            return nil
        }
        // A file that grows after the check is still read only up to the limit.
        let limit = Int(sizeLimit)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while data.count <= limit {
            let wanted = min(buffer.count, limit + 1 - data.count)
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, wanted) }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        guard data.count <= limit else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
