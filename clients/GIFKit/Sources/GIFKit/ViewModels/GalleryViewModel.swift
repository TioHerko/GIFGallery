#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import Foundation
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
public final class GalleryViewModel {
    public var gifs: [GIFItem] = []

    /// Raw GIF bytes keyed by GIF id. Deliberately not observed: cells load
    /// their own data via `loadGIFData(for:)`, so a finished download
    /// re-renders only its own cell instead of the whole grid. Bounded —
    /// evicted entries re-fetch through URLSession's disk cache.
    @ObservationIgnored private let gifDataCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    public var searchQuery = ""
    public var selectedTag: String?

    /// Where the sort preference lives — the app-group suite, so the app and
    /// its share extension agree.
    public static let sortDefaultsKey = "gallerySort"

    /// Sorting runs over the already-fetched list, so changing it re-renders
    /// immediately instead of refetching. Persisted so the choice survives a
    /// relaunch, the way the server remembers it for the web gallery.
    public var sortOrder: GallerySort {
        didSet {
            guard sortOrder != oldValue else { return }
            SharedStore.defaults.set(sortOrder.rawValue, forKey: Self.sortDefaultsKey)
        }
    }

    /// The GIFs to display, in the chosen order.
    public var sortedGIFs: [GIFItem] { sortOrder.sorted(gifs) }
    public var availableTags: [Tag] = []
    public var isLoading = false
    public var errorMessage: String?
    public var gifsPaused = false

    /// Upload limits from the server, fetched once and cached.
    public var serverConfig: ServerConfig?

    // Sheets
    public var editingTagsGIF: GIFItem?
    public var renamingGIF: GIFItem?
    public var showingUpload = false
    public var deletingGIF: GIFItem?

    private var searchTask: Task<Void, Never>?
    private var autoPauseTask: Task<Void, Never>?

    public static let autoPauseDelay: Duration = .seconds(15)

    public init() {
        let stored = SharedStore.defaults.string(forKey: Self.sortDefaultsKey)
        sortOrder = stored.flatMap(GallerySort.init(rawValue:)) ?? .default
    }

    private var client: APIClient? {
        SharedStore.makeClient()
    }

    public var isConfigured: Bool {
        client != nil
    }

    public func fetchGIFs() async {
        guard isConfigured else { return }
        isLoading = true
        errorMessage = nil
        do {
            let tag = selectedTag?.isEmpty == true ? nil : selectedTag
            let query = searchQuery.isEmpty ? nil : searchQuery
            gifs = try await client!.listGIFs(tag: tag, query: query)
            rebuildTags()
        } catch is CancellationError {
            // SwiftUI cancels in-flight .task/.refreshable fetches on view
            // updates; not a user-facing failure.
        } catch let error as URLError where error.code == .cancelled {
            // Same as above, surfaced through URLSession.
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    public func fetchGIFsIfConfigured() async {
        guard isConfigured else { return }
        await fetchGIFs()
    }

    /// The server's max video duration (seconds), fetching+caching the config
    /// on first use. Nil if the server can't be reached or isn't configured —
    /// callers then skip the client-side check and let the server decide.
    public func videoMaxDurationSeconds() async -> Double? {
        if serverConfig == nil, let client {
            serverConfig = try? await client.fetchConfig()
        }
        return serverConfig?.videoMaxDurationSeconds
    }

    public func scheduleAutoPause() {
        autoPauseTask?.cancel()
        autoPauseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.autoPauseDelay)
            guard !Task.isCancelled else { return }
            self?.gifsPaused = true
        }
    }

    public func cancelAutoPauseAndResume() {
        autoPauseTask?.cancel()
        autoPauseTask = nil
        gifsPaused = false
    }

    public func debouncedSearch() {
        searchTask?.cancel()
        searchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await fetchGIFs()
        }
    }

    /// Returns the GIF's raw bytes, from cache or the network. Nil on
    /// failure — the grid keeps showing that cell's placeholder.
    public func loadGIFData(for gif: GIFItem) async -> Data? {
        if let cached = gifDataCache.object(forKey: gif.id as NSString) {
            return cached as Data
        }
        guard let client, let url = URL(string: gif.displayUrl) else { return nil }
        do {
            let data = try await client.fetchGIFData(from: url)
            gifDataCache.setObject(data as NSData, forKey: gif.id as NSString, cost: data.count)
            return data
        } catch {
            return nil
        }
    }

    /// Returns the full-size GIF's bytes (never the thumbnail), for the
    /// hover preview. Cached under its own key so it doesn't evict the
    /// grid's thumbnail for the same GIF.
    public func loadFullGIFData(for gif: GIFItem) async -> Data? {
        guard gif.url != gif.displayUrl else { return await loadGIFData(for: gif) }
        let key = "\(gif.id)/full" as NSString
        if let cached = gifDataCache.object(forKey: key) {
            return cached as Data
        }
        guard let client, let url = URL(string: gif.url) else { return nil }
        do {
            let data = try await client.fetchGIFData(from: url)
            gifDataCache.setObject(data as NSData, forKey: key, cost: data.count)
            return data
        } catch {
            return nil
        }
    }

    /// Puts `text` on the system pasteboard.
    private func setPasteboard(_ text: String) {
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }

    public func copyEmbedURL(_ gif: GIFItem) {
        setPasteboard(gif.embedUrl)
        Task { try? await client?.trackCopy(id: gif.id) }
    }

    public func copyRawURL(_ gif: GIFItem) {
        setPasteboard(gif.url)
        Task { try? await client?.trackCopy(id: gif.id) }
    }

    #if os(macOS)
    public func sendToDiscord(_ gif: GIFItem) async -> Bool {
        do {
            try await DiscordPaste.send(gif.url)
            Task { try? await client?.trackCopy(id: gif.id) }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
    #endif

    /// Downloads the full-size GIF to a temporary `.gif` file (`.jpg`/`.png`
    /// for still images). Messages needs
    /// the file, not the URL: a URL becomes a link card, a file arrives as
    /// the animated GIF itself.
    public func exportGIFFile(_ gif: GIFItem) async throws -> URL {
        guard let data = await loadFullGIFData(for: gif) else {
            throw GIFExport.ExportError.downloadFailed
        }
        return try GIFExport.write(data, for: gif)
    }

    /// Puts the GIF itself on the pasteboard, so pasting into Messages (or
    /// Mail, Notes…) attaches the animation instead of a link. macOS copies
    /// the file, which is how Finder copies one; iOS copies the bytes under
    /// their own type (GIF, or JPEG/PNG for still images), which is what
    /// Messages pastes from.
    public func copyGIF(_ gif: GIFItem) async -> Bool {
        do {
            #if canImport(AppKit)
            let file = try await exportGIFFile(gif)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([file as NSURL])
            #elseif canImport(UIKit)
            guard let data = await loadFullGIFData(for: gif) else {
                throw GIFExport.ExportError.downloadFailed
            }
            let type = UploadMedia.describe(data).flatMap { UTType(mimeType: $0.contentType) } ?? .gif
            UIPasteboard.general.setData(data, forPasteboardType: type.identifier)
            #endif
            trackShare(gif)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    #if os(macOS)
    /// Opens the Messages compose panel with the GIF attached.
    public func sendToMessages(_ gif: GIFItem) async {
        do {
            let file = try await exportGIFFile(gif)
            try MessagesShare.compose(file) { [weak self] in self?.trackShare(gif) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
    #endif

    /// Records a completed share (e.g. via the iOS share sheet) against the
    /// server's copy counter.
    public func trackShare(_ gif: GIFItem) {
        Task { try? await client?.trackCopy(id: gif.id) }
    }

    public func updateTags(_ gif: GIFItem, tags: String) async {
        guard let client else { return }
        do {
            let newTags = try await client.updateTags(id: gif.id, tags: tags)
            if let idx = gifs.firstIndex(where: { $0.id == gif.id }) {
                gifs[idx].tags = newTags
                rebuildTags()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func rename(_ gif: GIFItem, to title: String) async {
        guard let client else { return }
        do {
            let newTitle = try await client.rename(id: gif.id, title: title)
            if let idx = gifs.firstIndex(where: { $0.id == gif.id }) {
                gifs[idx].title = newTitle
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func delete(_ gif: GIFItem) async {
        guard let client else { return }
        do {
            try await client.delete(id: gif.id)
            gifs.removeAll { $0.id == gif.id }
            gifDataCache.removeObject(forKey: gif.id as NSString)
            rebuildTags()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func upload(files: [URL], tags: String, titlePrefix: String, details: [UploadItemDetails?] = []) async {
        guard let client else { return }
        do {
            _ = try await client.upload(files: files, tags: tags, titlePrefix: titlePrefix, details: details)
            await fetchGIFs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func upload(
        payloads: [SharePayload], tags: String, titlePrefix: String, details: [UploadItemDetails?] = []
    ) async {
        guard let client else { return }
        do {
            _ = try await client.upload(payloads: payloads, tags: tags, titlePrefix: titlePrefix, details: details)
            await fetchGIFs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func rebuildTags() {
        var seen = Set<String>()
        var tags: [Tag] = []
        for gif in gifs {
            for tag in gif.tags where seen.insert(tag.slug).inserted {
                tags.append(tag)
            }
        }
        availableTags = tags.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
