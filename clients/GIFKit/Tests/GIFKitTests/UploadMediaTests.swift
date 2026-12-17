import Foundation
import Testing
@testable import GIFKit

// Header-only fixtures: the sniffer only ever looks at the leading bytes,
// so these mirror the way the server tests build minimal magic-byte samples.
private let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
private let jpegHeader = Data([0xFF, 0xD8, 0xFF])
private func webpHeader() -> Data {
    Data("RIFF".utf8) + Data([0x24, 0x00, 0x00, 0x00]) + Data("WEBP".utf8)
}
private func heifHeader(_ brand: String = "heic") -> Data {
    Data([0x00, 0x00, 0x00, 0x18]) + Data("ftyp".utf8) + Data(brand.utf8) + Data("mif1".utf8)
}
private let mp4Header = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypmp42".utf8)
private let qtHeader = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypqt  ".utf8)
private let mkvHeader = Data([0x1A, 0x45, 0xDF, 0xA3])
private let gifHeader = Data("GIF89a".utf8)

/// `describe` as an "ext:contentType" string (optional tuples don't get
/// `==` promotion in Swift, so flatten to a comparable value).
private func described(_ data: Data) -> String? {
    UploadMedia.describe(data).map { "\($0.ext):\($0.contentType)" }
}

@Suite("UploadMedia")
struct UploadMediaTests {
    @Test("GIF is described as image/gif")
    func gif() {
        #expect(described(gifHeader) == "gif:image/gif")
    }

    @Test("PNG, JPEG and WebP headers are described as still images")
    func images() {
        #expect(described(pngHeader) == "png:image/png")
        #expect(described(jpegHeader) == "jpg:image/jpeg")
        #expect(described(webpHeader()) == "webp:image/webp")
    }

    @Test("HEIF headers are described as still images, not video")
    func heifBeatsVideo() {
        for brand in ["heic", "heix", "hevc", "hevx", "heim", "heis",
                      "hevm", "hevs", "mif1", "msf1", "avis"] {
            let header = heifHeader(brand)
            #expect(UploadMedia.isHEIF(header), "brand \(brand) should be HEIF")
            #expect(UploadMedia.describe(header)?.contentType == "image/heif",
                    "brand \(brand) should describe as an image")
        }
    }

    @Test("Video headers still describe as videos")
    func videos() {
        #expect(described(mp4Header)?.hasSuffix("video/mp4") == true)
        #expect(described(qtHeader)?.hasSuffix("video/quicktime") == true)
        #expect(described(mkvHeader)?.hasSuffix("video/x-matroska") == true)
    }

    @Test("Unknown bytes are rejected")
    func garbage() {
        #expect(described(Data("<script>alert(1)</script>".utf8)) == nil)
        #expect(described(Data()) == nil)
        // An ftyp box with a video brand is not HEIF.
        #expect(!UploadMedia.isHEIF(mp4Header))
    }

    @Test("isStaticImage covers exactly the sniffed image types")
    func staticImages() {
        #expect(UploadMedia.isStaticImage(pngHeader))
        #expect(UploadMedia.isStaticImage(jpegHeader))
        #expect(UploadMedia.isStaticImage(webpHeader()))
        #expect(UploadMedia.isStaticImage(heifHeader()))
        #expect(!UploadMedia.isStaticImage(gifHeader))
        #expect(!UploadMedia.isStaticImage(mp4Header))
    }

    @Test("Filename content types cover every accepted extension")
    func filenameContentTypes() {
        #expect(UploadMedia.contentType(forFilename: "a.gif") == "image/gif")
        #expect(UploadMedia.contentType(forFilename: "a.PNG") == "image/png")
        #expect(UploadMedia.contentType(forFilename: "a.jpg") == "image/jpeg")
        #expect(UploadMedia.contentType(forFilename: "a.jpeg") == "image/jpeg")
        #expect(UploadMedia.contentType(forFilename: "a.webp") == "image/webp")
        #expect(UploadMedia.contentType(forFilename: "a.heic") == "image/heif")
        #expect(UploadMedia.contentType(forFilename: "a.heif") == "image/heif")
        #expect(UploadMedia.contentType(forFilename: "a.mp4") == "video/mp4")
        #expect(UploadMedia.contentType(forFilename: "a.txt") == "application/octet-stream")
    }

    @Test("imageExtensions mirrors the server's IMAGE_EXTENSIONS")
    func imageExtensions() {
        #expect(Set(UploadMedia.imageExtensions) ==
                Set(["heif", "heic", "png", "jpg", "jpeg", "webp"]))
    }

    @Test("Picker content types include the image formats")
    func pickerTypes() {
        let types = UploadMedia.pickerContentTypes
        #expect(types.contains(.gif))
        #expect(types.contains(.png))
        #expect(types.contains(.jpeg))
        #expect(types.contains(.heif))
    }
}