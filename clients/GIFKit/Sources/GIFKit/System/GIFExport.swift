import Foundation

/// Writes a GIF (or a still image — the server serves those as JPEG/PNG from
/// the same URL) to a temporary file named for its real format, for handing
/// to Messages — the
/// iOS share sheet, the macOS share service and pasteboard, and the Messages
/// extension. Messages turns a link to a GIF into a link card (filename,
/// "GIF Image · 1.4 MB", domain) no matter what the server says about it;
/// only an attached file arrives as the animated GIF itself.
public enum GIFExport {
    public enum ExportError: LocalizedError {
        case downloadFailed

        public var errorDescription: String? {
            switch self {
            case .downloadFailed: "Couldn't download the GIF."
            }
        }
    }

    /// Exported files outlive the call that wrote them — a pasteboard or a
    /// Messages draft may still point at one — so they are only swept once
    /// they are this old.
    static let maxAge: TimeInterval = 24 * 60 * 60

    static var directory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("GIFExport", isDirectory: true)
    }

    /// Writes `data` to `<temp>/GIFExport/<id>/<title>.<ext>` and returns the
    /// file's URL; `<ext>` comes from the bytes (`gif`, `jpg`, `png`), since
    /// Messages and Finder trust the extension over the contents. Each GIF gets its own folder so the title can be the
    /// filename — it shows on Mail/AirDrop attachments and when saved —
    /// without two GIFs with the same title colliding.
    public static func write(_ data: Data, for gif: GIFItem) throws -> URL {
        sweep()
        let folder = directory.appendingPathComponent(safeComponent(gif.id), isDirectory: true)
        // Start clean so a renamed GIF doesn't leave its old name behind.
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(
            fileName(title: gif.title, id: gif.id, ext: fileExtension(for: data)))
        try data.write(to: url, options: .atomic)
        return url
    }

    /// The extension for `data`'s sniffed format, defaulting to `gif`.
    static func fileExtension(for data: Data) -> String {
        UploadMedia.describe(data)?.ext ?? "gif"
    }

    /// `<title>.<ext>`, with characters that are unsafe in a filename
    /// replaced, whitespace collapsed and length capped. Falls back to the id
    /// when nothing usable is left.
    static func fileName(title: String, id: String, ext: String = "gif") -> String {
        let unsafe = CharacterSet(charactersIn: "/\\:*?\"<>|")
            .union(.controlCharacters)
            .union(.newlines)
        var name = title.components(separatedBy: unsafe).joined(separator: " ")
        name = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // A leading dot would hide the file; a trailing ".<ext>" would double up.
        while name.hasPrefix(".") { name.removeFirst() }
        if name.lowercased().hasSuffix("." + ext) { name.removeLast(ext.count + 1) }
        name = String(name.prefix(80)).trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = safeComponent(id) }
        return name + "." + ext
    }

    /// The server's nanoid ids are already URL-safe; this only guarantees a
    /// hostile id can't climb out of the export folder.
    static func safeComponent(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(id.unicodeScalars.filter { allowed.contains($0) }.map(Character.init))
        return cleaned.isEmpty ? "gif" : cleaned
    }

    /// Deletes export folders older than `maxAge`.
    private static func sweep() {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for folder in folders {
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let modified, modified < cutoff {
                try? fm.removeItem(at: folder)
            }
        }
    }
}
