import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Agentmeister

/// Картинка 3×2 в нужном формате.
private func image(_ type: UTType) -> Data {
    let context = CGContext(data: nil, width: 3, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 3, height: 2))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("image-files-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func pixelSize(_ url: URL) -> CGSize? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    return CGSize(width: image.width, height: image.height)
}

private func board() -> NSPasteboard {
    let board = NSPasteboard(name: .init("agentmeister-test-\(UUID().uuidString)"))
    board.clearContents()
    return board
}

@Test func nativeFormatsStayAsTheyAre() throws {
    let dir = try folder()
    let url = dir.appendingPathComponent("shot.JPG")
    try image(.jpeg).write(to: url)
    #expect(ImageFiles.attachable(url) == url)
}

@Test(arguments: [UTType.tiff, .heic, .bmp])
func otherFormatsBecomePNG(_ type: UTType) throws {
    let dir = try folder()
    let url = dir.appendingPathComponent("photo." + type.preferredFilenameExtension!)
    try image(type).write(to: url)
    let attached = try #require(ImageFiles.attachable(url))
    #expect(attached.pathExtension == "png")
    #expect(attached.deletingPathExtension().lastPathComponent == "photo")
    #expect(pixelSize(attached) == CGSize(width: 3, height: 2))
}

@Test func filesSplitIntoImagesBrokenAndOthers() throws {
    let dir = try folder()
    let png = dir.appendingPathComponent("a.png"), tiff = dir.appendingPathComponent("b.tiff")
    let broken = dir.appendingPathComponent("c.heic"), text = dir.appendingPathComponent("d.txt")
    try image(.png).write(to: png)
    try image(.tiff).write(to: tiff)
    try Data("not an image".utf8).write(to: broken)
    try Data("hello".utf8).write(to: text)
    let pasted = ImageFiles.read(files: [png, tiff, broken, text, dir])
    #expect(pasted.images.count == 2)
    #expect(pasted.images.first == png)
    #expect(pasted.images.last?.pathExtension == "png")
    #expect(pasted.rejected == ["c.heic"])
    #expect(pasted.others == ["d.txt", dir.lastPathComponent])
    #expect(ImageFiles.message(pasted, l: L("en")) != nil)
}

@Test func tiffOnTheClipboardBecomesPNG() throws {
    let board = board()
    board.setData(image(.tiff), forType: .tiff)
    let pasted = try #require(ImageFiles.read(board))
    #expect(pasted.images.count == 1)
    #expect(pasted.images.first?.pathExtension == "png")
    #expect(pasted.rejected.isEmpty)
    #expect(ImageFiles.message(pasted, l: L("en")) == nil)
}

@Test func brokenImageOnTheClipboardIsRejected() throws {
    let board = board()
    board.setData(Data("junk".utf8), forType: .init(UTType.heic.identifier))
    let pasted = try #require(ImageFiles.read(board))
    #expect(pasted.images.isEmpty)
    #expect(pasted.rejected == ["HEIC"])
}

@Test func imageWithItsAddressPastesTheImage() throws {
    let board = board()
    let item = NSPasteboardItem()
    item.setData(image(.png), forType: .png)
    item.setString("https://example.com/pic.png", forType: .string)
    board.writeObjects([item])
    #expect(try #require(ImageFiles.read(board)).images.count == 1)
}

@Test func textWithItsSnapshotPastesTheText() {
    let board = board()
    let item = NSPasteboardItem()
    item.setData(image(.tiff), forType: .tiff)
    item.setString("Revenue 42", forType: .string)
    board.writeObjects([item])
    #expect(ImageFiles.read(board) == nil)
}

@Test func plainTextIsNotAnImage() {
    let board = board()
    board.setString("hello", forType: .string)
    #expect(ImageFiles.read(board) == nil)
}

@Test func severalFilesFromFinder() throws {
    let dir = try folder()
    let a = dir.appendingPathComponent("a.png"), b = dir.appendingPathComponent("b.bmp")
    try image(.png).write(to: a)
    try image(.bmp).write(to: b)
    let board = board()
    board.writeObjects([a as NSURL, b as NSURL])
    let pasted = try #require(ImageFiles.read(board))
    #expect(pasted.images.count == 2)
    #expect(pasted.others.isEmpty && pasted.rejected.isEmpty)
}
