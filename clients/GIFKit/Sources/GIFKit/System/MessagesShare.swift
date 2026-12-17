#if os(macOS)
import AppKit

/// Hands a GIF file to the system Messages share service, which opens its
/// compose panel with the GIF attached. Attaching the file is what makes
/// Messages send the animation itself rather than a link card.
@MainActor
enum MessagesShare {
    enum ShareError: LocalizedError {
        case unavailable

        var errorDescription: String? {
            "Messages isn't available for sharing on this Mac."
        }
    }

    /// NSSharingService holds its delegate weakly; this keeps each one alive
    /// until its share finishes or fails.
    private static var inFlight: [ObjectIdentifier: Delegate] = [:]

    static func compose(_ file: URL, onShared: @escaping @MainActor () -> Void) throws {
        guard let service = NSSharingService(named: .composeMessage),
              service.canPerform(withItems: [file])
        else { throw ShareError.unavailable }

        let key = ObjectIdentifier(service)
        let delegate = Delegate { shared in
            inFlight[key] = nil
            if shared { onShared() }
        }
        inFlight[key] = delegate
        service.delegate = delegate
        service.perform(withItems: [file])
    }

    private final class Delegate: NSObject, NSSharingServiceDelegate {
        let finished: @MainActor (_ shared: Bool) -> Void

        init(finished: @escaping @MainActor (_ shared: Bool) -> Void) {
            self.finished = finished
        }

        func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
            MainActor.assumeIsolated { finished(true) }
        }

        func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
            MainActor.assumeIsolated { finished(false) }
        }

        /// Attaches the compose panel to the gallery window instead of
        /// floating it free.
        func sharingService(
            _ sharingService: NSSharingService,
            sourceWindowForShareItems items: [Any],
            sharingContentScope: UnsafeMutablePointer<NSSharingService.SharingContentScope>
        ) -> NSWindow? {
            MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.mainWindow }
        }
    }
}
#endif
