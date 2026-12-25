import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Generated pixels only. Never invoke the camera, Photos or a real agent.
func canvas(_ width: Int, _ height: Int) -> CGContext {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
}

func fixture(_ width: Int, _ height: Int) -> CGImage {
    let context = canvas(width, height)
    for i in 0..<4 {
        context.setFillColor(gray: CGFloat(i) / 3, alpha: 1)
        context.fill(CGRect(x: i % 2 * width / 2, y: i / 2 * height / 2, width: width / 2, height: height / 2))
    }
    return context.makeImage()!
}

func corners(_ image: CGImage) -> [Int] {
    let ctx = canvas(2, 2)
    ctx.interpolationQuality = .none
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
    return (0..<4).map { i in
        Int((Double(ctx.data!.load(fromByteOffset: i / 2 * ctx.bytesPerRow + i % 2 * 4, as: UInt8.self)) / 85).rounded())
    }
}

func decode(_ data: Data) -> CGImage {
    precondition(data.count <= 4 * 1024 * 1024)
    let source = CGImageSourceCreateWithData(data as CFData, nil)!
    precondition(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
    let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
    precondition(metadata[kCGImagePropertyGPSDictionary] == nil && metadata[kCGImagePropertyOrientation] == nil)
    precondition(!String(describing: metadata).contains("DO_NOT_SEND"))
    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
    precondition(max(image.width, image.height) <= 2048)
    return image
}

let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("fixture.jpg")
let original = fixture(240, 160)
let expected = [[2,3,0,1], [3,2,1,0], [1,0,3,2], [0,1,2,3],
                [2,0,3,1], [0,2,1,3], [1,3,0,2], [3,1,2,0]]
for raw in 1...8 {
    let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    let properties: [CFString: Any] = [
        kCGImagePropertyOrientation: raw,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "DO_NOT_SEND"],
        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 45, kCGImagePropertyGPSLatitudeRef: "N"]
    ]
    CGImageDestinationAddImage(writer, original, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(writer))
    let library = try PhotoAttachment.library(url)
    let camera = try PhotoAttachment.camera(original, orientation: CGImagePropertyOrientation(rawValue: UInt32(raw))!)
    for image in [library, camera] {
        let sent = decode(try PhotoAttachment.jpeg(image, crop: PhotoAttachment.full))
        precondition(sent.width == (raw <= 4 ? 240 : 160) && corners(sent) == expected[raw-1])
        let topLeft = decode(try PhotoAttachment.jpeg(image, crop: CGRect(x: 0, y: 0, width: 0.5, height: 0.5)))
        precondition(topLeft.width == sent.width / 2 && Set(corners(topLeft)) == [expected[raw-1][0]])
    }
}

let large = fixture(4032, 3024)
let camera = PhotoAttachment.Selection.camera(large, orientation: .right)
let uncropped = decode(try camera.jpeg())
precondition(uncropped.width == 1536 && uncropped.height == 2048 && corners(uncropped) == expected[5])
let source = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(source, large, [kCGImagePropertyOrientation: 6] as CFDictionary)
precondition(CGImageDestinationFinalize(source))
let working = try PhotoAttachment.library(url)
precondition(working.width == 2304 && working.height == 3072)
let full = decode(try PhotoAttachment.jpeg(working, crop: PhotoAttachment.full))
precondition(full.width == 1536 && full.height == 2048)
let selected = PhotoAttachment.Selection.library(working, crop: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
let detail = decode(try selected.jpeg())
precondition(detail.width == 1152 && detail.height == 1536)
let noise = canvas(2048, 2048)
arc4random_buf(noise.data!, noise.bytesPerRow * noise.height)
let noisy = try PhotoAttachment.jpeg(noise.makeImage()!, crop: PhotoAttachment.full)
_ = decode(noisy)
try Data("invalid".utf8).write(to: url)
precondition((try? PhotoAttachment.library(url)) == nil)
print("Verified camera and library orientations, crops, metadata removal, dimensions, invalid data and JPEG size (noise: \(noisy.count) bytes)")

// The caller returns before encoding and can change chats without retargeting the work.
var bot = "first", route = "original", scope = "server|installation"
let captured = PhotoAttachment.Destination(scope: scope, botID: bot, routeID: route)
var enqueued = 0, completions = 0
let pending = selected.handoff(to: captured) { data, destination in
    precondition(bot == "other" && destination.botID == "first" && destination.routeID == "original")
    precondition(scope != destination.scope && destination.scope == "server|installation")
    precondition(completions == 0)
    precondition(decode(data).width == 1152)
    enqueued += 1
} finished: { message in
    precondition(message == nil)
    completions += 1
}
precondition(enqueued == 0 && completions == 0)
bot = "other"
route = "replacement"
scope = "replacement|installation"
await pending.value
precondition(enqueued == 1 && completions == 1)
let invalid = PhotoAttachment.Selection.library(original, crop: .zero)
await invalid.handoff(to: captured) { _, _ in
    fatalError("Invalid selection reached the outbox")
} finished: { message in
    precondition(message != nil)
    completions += 1
}.value
await PhotoAttachment.Selection.camera(original, orientation: .up).handoff(to: captured) { _, destination in
    precondition(destination == captured)
    throw CocoaError(.fileWriteUnknown)
} finished: { message in
    precondition(message != nil)
    completions += 1
}.value
precondition(completions == 3)
print("Verified asynchronous handoff, frozen recipient, preparation failure and enqueue failure")

let thumb = decode(PhotoAttachment.thumbnail(try camera.jpeg())!)
precondition(thumb.width == 135 && thumb.height == 180 && corners(thumb) == expected[5])
precondition(PhotoAttachment.thumbnail(Data("invalid".utf8)) == nil)
let canceled = Task { @MainActor in PhotoAttachment.thumbnail(noisy) }
canceled.cancel()
let value = await canceled.value
precondition(value == nil)
print("Verified thumbnail orientation, metadata, dimensions, corrupt input and cancellation")
