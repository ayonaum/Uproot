import SwiftUI
import UprootCore

/// Shows a type icon until the package or process icon is ready.
struct ItemIcon: View {
    let item: FoundItem
    @State private var loaded: (path: String, image: NSImage)?

    var body: some View {
        let preview = IconCache.preview(for: item)
        // Keep the displayed image even if the cache evicts it, but never reuse it for another path.
        let image = loaded?.path == preview.loadPath ? loaded?.image : nil
        let icon = Image(nsImage: image ?? preview.image).resizable().interpolation(.high)
        if let path = preview.loadPath, image == nil {
            icon.task(id: path) {
                guard let image = await IconCache.loadIcon(at: path), Task.isCancelled == false else { return }
                loaded = (path, image)
            }
        } else {
            icon
        }
    }
}
