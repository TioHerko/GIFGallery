import os
import SwiftUI
import UIKit

/// UIActivityViewController wrapper. SwiftUI's ShareLink has no completion
/// callback, and we want to count only shares the user actually finishes.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let onComplete: (_ completed: Bool) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            onComplete(completed)
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Shares a GIF as its URL everywhere except Messages, which gets the GIF
/// file. Given the URL, Messages sends a link card (filename, "GIF Image",
/// domain) instead of the animation, and no server metadata changes that.
/// Everyone else keeps the URL: Discord and most chat apps unfurl it into
/// the animated embed, the same as pasting it.
///
/// The file is downloaded as soon as the sheet opens, so it's usually ready
/// by the time Messages is tapped. If it isn't, `item` runs on a background
/// thread and the sheet shows its own progress while it waits.
final class GIFActivityItemProvider: UIActivityItemProvider, @unchecked Sendable {
    private let webURL: URL
    private let file: Task<URL?, Never>

    init(webURL: URL, file: Task<URL?, Never>) {
        self.webURL = webURL
        self.file = file
        super.init(placeholderItem: webURL)
    }

    override var item: Any {
        guard activityType == .message else { return webURL }
        let result = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        let file = self.file
        Task.detached {
            let url = await file.value
            result.withLock { $0 = url }
            done.signal()
        }
        done.wait()
        // A failed download still sends something: the link.
        return result.withLock { $0 } ?? webURL
    }
}
