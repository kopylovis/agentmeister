import AppKit
import Testing
@testable import Agentmeister

func testImageFile(_ size: NSSize = NSSize(width: 120, height: 80)) throws -> URL {
    let image = NSImage(size: size, flipped: false) { rect in
        NSColor.systemTeal.setFill()
        rect.fill()
        return true
    }
    let tiff = try #require(image.tiffRepresentation)
    let rep = try #require(NSBitmapImageRep(data: tiff))
    let png = try #require(rep.representation(using: .png, properties: [:]))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("agentmeister-test-\(UUID().uuidString).png")
    try png.write(to: url)
    return url
}

@Test func imageTokensBecomeThumbnailsAndComeBackAsText() throws {
    let url = try testImageFile()
    defer { try? FileManager.default.removeItem(at: url) }
    let text = "Смотри [Image #1] и [Image #2]\nконец"
    let rich = InputImages.attributed(text, attributes: [:]) { $0 == 1 ? url : nil }
    // #1 is a single attachment character, #2 without a known file stays text
    #expect(rich.length == (text as NSString).length - "[Image #1]".utf16.count + 1)
    #expect(InputImages.plain(rich) == text)
    let at = (rich.string as NSString).range(of: "\u{FFFC}")
    let attachment = rich.attribute(.attachment, at: at.location, effectiveRange: nil) as? InputImages.Attachment
    #expect(attachment?.number == 1)
    #expect(attachment?.image?.size.height == InputImages.height)
    #expect(InputImages.plain(rich, range: at) == "[Image #1]")
    #expect(InputImages.plain(rich, range: NSRange(location: 0, length: at.location + 1)) == "Смотри [Image #1]")
}

@Test func lineNumbersCountLineBreaksBeforeAPosition() {
    let text = "first\nsecond\n\nfourth" as NSString
    #expect(LineNumberRuler.line(at: 0, in: text) == 1)
    #expect(LineNumberRuler.line(at: 6, in: text) == 2)
    #expect(LineNumberRuler.line(at: 13, in: text) == 3)
    #expect(LineNumberRuler.line(at: 14, in: text) == 4)
    #expect(LineNumberRuler.line(at: 99, in: text) == 4)
}
