import os

/// Shares a single snapshot of each bundle's metadata across the stages of one scan.
final class BundleInfoCache: @unchecked Sendable {
    /// A missing dictionary key has not been queried. A stored nil means the read failed.
    private let entries = OSAllocatedUnfairLock(initialState: [String: BundleInspector.Info?]())

    func info(atPath path: String, read: @Sendable () -> BundleInspector.Info?) -> BundleInspector.Info? {
        entries.withLock { values in
            if let cached = values[path] { return cached }
            let result = read()
            values.updateValue(result, forKey: path)
            return result
        }
    }
}
