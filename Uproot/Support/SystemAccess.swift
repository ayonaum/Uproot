import AppKit
import UniformTypeIdentifiers
import UprootCore

/// Full Disk Access, the privacy permission that lets the scan read every folder and
/// lets removal touch other apps' files without a string of separate prompts.
enum FullDiskAccess {
    /// macOS has no call for asking; reading the privacy database is the customary test,
    /// because only apps with Full Disk Access may open it.
    static var isGranted: Bool {
        let path = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    static func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    /// The permission takes effect on the next launch, so offer to do that for the user.
    @MainActor static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            // Quit only once the new copy is up; otherwise a failed relaunch would just close the app.
            guard error == nil else { return }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}

/// Rows can ask for an icon synchronously without looking up a file on disk.
@MainActor enum IconCache {
    private static let typeIcons = NSCache<NSString, NSImage>()
    private static let pathIcons = NSCache<NSString, NSImage>()
    private static let receipt = symbol("shippingbox.fill")

    /// A bundle and several of its processes can all be waiting for the same icon.
    private struct Load {
        let operation: BlockOperation
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private static var loads: [String: Load] = [:]
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    static func icon(for item: FoundItem) -> NSImage {
        preview(for: item).image
    }

    /// Return a path only on a cache miss so a visible row can skip the loading task on a hit.
    static func preview(for item: FoundItem) -> (image: NSImage, loadPath: String?) {
        let path = iconPath(for: item)
        if let path, let image = pathIcons.object(forKey: path as NSString) { return (image, nil) }

        let type: UTType
        switch item.kind {
        case .receipt: return (receipt, nil)
        case .folder: type = .folder
        case .symlink: type = .symbolicLink
        case .volume: type = .volume
        case .process: type = path == item.path ? .executable : .applicationBundle
        case .file, .bundle:
            let suffix = (item.name as NSString).pathExtension
            // Map dynamic identifiers to one generic icon for all unknown extensions.
            if suffix.isEmpty == false, let known = UTType(filenameExtension: suffix), known.isDynamic == false {
                type = known
            } else {
                type = .data
            }
        }
        let key = type.identifier as NSString
        if let cached = typeIcons.object(forKey: key) { return (cached, path) }
        let image = NSWorkspace.shared.icon(for: type)
        typeIcons.setObject(image, forKey: key)
        return (image, path)
    }

    /// Only packages and processes need an icon specific to a path.
    private static func iconPath(for item: FoundItem) -> String? {
        switch item.kind {
        case .bundle: item.path
        case .process: enclosingApp(of: item.path) ?? item.path
        case .file, .folder, .symlink, .volume, .receipt: nil
        }
    }

    /// Cancel a queued lookup when the last row waiting for it goes off screen.
    static func loadIcon(at path: String) async -> NSImage? {
        let key = path as NSString
        if let image = pathIcons.object(forKey: key) { return image }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                if loads[path] == nil { startLoading(path) }
                loads[path]?.waiters[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in
                guard let waiter = loads[path]?.waiters.removeValue(forKey: id) else { return }
                if loads[path]?.waiters.isEmpty == true {
                    loads.removeValue(forKey: path)?.operation.cancel()
                }
                waiter.resume()
            }
        }
        return pathIcons.object(forKey: key)
    }

    /// A synchronous lookup can block on a remote volume. Keep it off the main and cooperative queues.
    private static func startLoading(_ path: String) {
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak operation] in
            guard let operation, operation.isCancelled == false else { return }
            #if DEBUG
            dispatchPrecondition(condition: .notOnQueue(.main))
            #endif
            let image = NSWorkspace.shared.icon(forFile: path)
            Task { @MainActor in
                // A cancelled lookup can finish after a new row has requested the same path.
                guard loads[path]?.operation === operation else { return }
                pathIcons.setObject(image, forKey: path as NSString)
                let load = loads.removeValue(forKey: path)
                load?.waiters.values.forEach { $0.resume() }
            }
        }
        loads[path] = Load(operation: operation)
        queue.addOperation(operation)
    }

    private static func symbol(_ name: String) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 18, weight: .regular)
            .applying(.init(hierarchicalColor: .secondaryLabelColor))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) ?? NSImage()
    }

    /// Walk up the executable path without copying intermediate directories.
    private static func enclosingApp(of path: String) -> String? {
        var current = path.utf8[...]
        while current.endIndex > current.startIndex {
            let suffix = current.suffix(4)
            // Only the three ASCII letters of the extension need case folding.
            if suffix.first == UInt8(ascii: "."),
               suffix.dropFirst().elementsEqual("app".utf8, by: { $0 | 0x20 == $1 }) {
                return String(decoding: current, as: UTF8.self)
            }
            guard let slash = current.lastIndex(of: UInt8(ascii: "/")) else { break }
            current = current[..<slash]
        }
        return nil
    }
}

@MainActor enum Finder {
    static func reveal(_ items: [FoundItem]) {
        let urls = items.filter { $0.kind != .receipt }.map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    static func reveal(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
