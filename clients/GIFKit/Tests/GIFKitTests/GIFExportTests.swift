import Foundation
import Testing
@testable import GIFKit

private func makeGIF(id: String, title: String) -> GIFItem {
    let json = """
    {"id": \(String(reflecting: id)), "title": \(String(reflecting: title)),
     "url": "https://example.test/x.gif", "thumbnail_url": null,
     "embed_url": "https://example.test/x/", "tags": [], "copy_count": 0,
     "created_at": "2026-01-01T00:00:00+00:00"}
    """
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try! decoder.decode(GIFItem.self, from: Data(json.utf8))
}

@Suite struct GIFExportFileNameTests {
    @Test func usesTheTitle() {
        #expect(GIFExport.fileName(title: "Clippy waves", id: "abc") == "Clippy waves.gif")
    }

    @Test func replacesPathAndReservedCharacters() {
        #expect(GIFExport.fileName(title: "a/b\\c:d*e?f\"g<h>i|j", id: "abc") == "a b c d e f g h i j.gif")
    }

    @Test func collapsesWhitespaceAndNewlines() {
        #expect(GIFExport.fileName(title: "  so \n\t  cool  ", id: "abc") == "so cool.gif")
    }

    @Test func dropsLeadingDotsSoTheFileIsntHidden() {
        #expect(GIFExport.fileName(title: "...hidden", id: "abc") == "hidden.gif")
    }

    @Test func doesNotDoubleTheExtension() {
        #expect(GIFExport.fileName(title: "party.GIF", id: "abc") == "party.gif")
    }

    @Test func capsTheLength() {
        let name = GIFExport.fileName(title: String(repeating: "x", count: 300), id: "abc")
        #expect(name == String(repeating: "x", count: 80) + ".gif")
    }

    @Test func fallsBackToTheIdWhenNothingIsLeft() {
        #expect(GIFExport.fileName(title: " / : ", id: "r-GyUTg11L8u") == "r-GyUTg11L8u.gif")
    }

    @Test func hostileIdsStayInsideTheExportFolder() {
        #expect(GIFExport.safeComponent("../../etc") == "etc")
        #expect(GIFExport.safeComponent("../") == "gif")
    }
}

@Suite struct GIFExportWriteTests {
    @Test func writesTheBytesUnderTheTitle() throws {
        let data = Data("GIF89a-test".utf8)
        let gif = makeGIF(id: "export-test-1", title: "Hello there")
        let url = try GIFExport.write(data, for: gif)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        #expect(url.lastPathComponent == "Hello there.gif")
        #expect(url.deletingLastPathComponent().lastPathComponent == "export-test-1")
        #expect(try Data(contentsOf: url) == data)
    }

    @Test func stillImagesAreNamedForTheirFormat() throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data("jfif".utf8)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        for (data, name) in [(jpeg, "Photo.jpg"), (png, "Photo.png")] {
            let url = try GIFExport.write(data, for: makeGIF(id: "export-test-3", title: "Photo"))
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            #expect(url.lastPathComponent == name)
        }
    }

    @Test func aTrailingMatchingExtensionIsNotDoubled() {
        #expect(GIFExport.fileName(title: "sunset.JPG", id: "abc", ext: "jpg") == "sunset.jpg")
    }

    @Test func aRenameReplacesTheOldFile() throws {
        let first = try GIFExport.write(Data("one".utf8), for: makeGIF(id: "export-test-2", title: "Old"))
        let second = try GIFExport.write(Data("two".utf8), for: makeGIF(id: "export-test-2", title: "New"))
        defer { try? FileManager.default.removeItem(at: second.deletingLastPathComponent()) }

        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(try Data(contentsOf: second) == Data("two".utf8))
    }
}
