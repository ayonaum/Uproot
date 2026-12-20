import Foundation

/// The real path, links resolved and "/var" written as "/private/var", the way the remover
/// pins items down. Foundation's `resolvingSymlinksInPath` drops "/private" instead.
func real(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}
