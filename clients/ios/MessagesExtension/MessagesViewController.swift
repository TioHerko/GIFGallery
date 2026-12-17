import GIFKit
import Messages
import SwiftUI
import UIKit

/// Principal class of the Messages extension — GIF Lobster in the Messages
/// + menu. Tapping a GIF inserts the GIF *file* into the message being
/// composed, so it arrives as the animation itself rather than a link card.
final class MessagesViewController: MSMessagesAppViewController {
    private var viewModel: GalleryViewModel?
    private let picker = PickerState()

    override func viewDidLoad() {
        super.viewDidLoad()
        // Before the view model exists: its init reads the shared defaults.
        SharedStore.configure()
        // Extensions start with a tiny URL cache. Keep thumbnails across
        // opens on disk, but stay light in memory — Messages extensions run
        // under a tighter memory limit than the app.
        APIClient.installPersistentCache(
            memoryBytes: 8 * 1024 * 1024,
            diskBytes: 128 * 1024 * 1024
        )
        let viewModel = GalleryViewModel()
        self.viewModel = viewModel

        let host = UIHostingController(
            rootView: GIFPickerView(
                viewModel: viewModel,
                picker: picker,
                onExpand: { [weak self] in self?.requestPresentationStyle(.expanded) },
                onPick: { [weak self] gif in self?.insert(gif) }
            )
        )
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    override func willBecomeActive(with conversation: MSConversation) {
        super.willBecomeActive(with: conversation)
        picker.isExpanded = presentationStyle == .expanded
        guard let viewModel else { return }
        viewModel.cancelAutoPauseAndResume()
        // Refetch on every open: the gallery may have changed in the app
        // since the extension last ran.
        Task { await viewModel.fetchGIFsIfConfigured() }
    }

    override func didResignActive(with conversation: MSConversation) {
        super.didResignActive(with: conversation)
        viewModel?.gifsPaused = true
    }

    override func didTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        super.didTransition(to: presentationStyle)
        picker.isExpanded = presentationStyle == .expanded
    }

    private func insert(_ gif: GIFItem) {
        guard let viewModel, picker.sendingID == nil,
              let conversation = activeConversation
        else { return }
        picker.sendingID = gif.id
        viewModel.errorMessage = nil
        Task {
            defer { picker.sendingID = nil }
            do {
                let file = try await viewModel.exportGIFFile(gif)
                try await insertAttachment(file, into: conversation)
                viewModel.trackShare(gif)
                // Back to the conversation, GIF waiting in the input field.
                dismiss()
            } catch {
                viewModel.errorMessage = error.localizedDescription
            }
        }
    }

    /// Wraps the completion-handler API: its async import would send the
    /// non-Sendable conversation off the main actor.
    private func insertAttachment(_ file: URL, into conversation: MSConversation) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            conversation.insertAttachment(file, withAlternateFilename: file.lastPathComponent) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
