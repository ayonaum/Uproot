import Foundation

/// The product, vendor and exclusion fields accept the same separators and ignore case when checking for repeats.
public enum TokenInput {
    /// Append new tokens in the order typed, keep the first spelling and clear the draft.
    public static func commit(_ draft: inout String, into tokens: inout [String]) {
        for part in draft.split(whereSeparator: { ",;\n".contains($0) }) {
            let token = part.trimmingCharacters(in: .whitespaces)
            if token.isEmpty || tokens.contains(where: { $0.caseInsensitiveCompare(token) == .orderedSame }) {
                continue
            }
            tokens.append(token)
        }
        draft = ""
    }
}
