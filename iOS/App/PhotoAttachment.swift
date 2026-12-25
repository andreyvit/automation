import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Keep pixels for preparation, never the original file or its metadata.
enum PhotoAttachment {
    enum Failure: Error { case unreadable, tooLarge }
    static let workingEdge = 3072
    static let sendEdge = 2048
    static let byteLimit = 4 * 1024 * 1024
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    struct Destination: Sendable, Equatable {
        let scope: String
        let botID: String
        let routeID: String
    }

    enum Selection: Sendable {
        case camera(CGImage, orientation: CGImagePropertyOrientation)
        case library(CGImage, crop: CGRect)

        @MainActor @discardableResult
        func handoff(to recipient: Destination,
                     enqueue: @escaping @MainActor (Data, Destination) async throws -> Void,
                     finished: @escaping @MainActor (String?) -> Void) -> Task<Void, Never> {
            Task {
                let data: Data
                do {
                    data = try await Task.detached(priority: .userInitiated) { try jpeg() }.value
                } catch {
                    finished("Couldn’t prepare the photo. Please try again.")
                    return
                }
                do {
                    try await enqueue(data, recipient)
                    finished(nil)
                } catch {
                    finished("Couldn’t save this photo for the original chat. Check storage and the chat connection, then try again.")
                }
            }
        }

        func jpeg() throws -> Data {
            switch self {
            case let .camera(image, orientation):
                let upright = try PhotoAttachment.camera(image, orientation: orientation)
                return try PhotoAttachment.jpeg(upright, crop: full)
            case let .library(image, crop):
                return try PhotoAttachment.jpeg(image, crop: crop)
            }
        }
    }

    // Only materialize the small preview. Keep the full JPEG in the outbox.
    static func thumbnail(_ jpeg: Data) -> Data? {
        guard !Task.isCancelled, !jpeg.isEmpty, jpeg.count <= byteLimit,
              let source = CGImageSourceCreateWithData(jpeg as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 180,
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary), !Task.isCancelled else { return nil }
        return try? self.jpeg(pixels, crop: full)
    }

    static func library(_ url: URL) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: workingEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw Failure.unreadable }
        return image
    }

    static func camera(_ image: CGImage, orientation: CGImagePropertyOrientation) throws -> CGImage {
        let input = CIImage(cgImage: image).oriented(orientation)
        let scale = min(1, CGFloat(sendEdge) / max(input.extent.width, input.extent.height))
        let output = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        let size = CGSize(width: max(1, output.extent.width.rounded()), height: max(1, output.extent.height.rounded()))
        guard let result = CIContext(options: [.cacheIntermediates: false])
            .createCGImage(output, from: CGRect(origin: .zero, size: size), format: .RGBA8,
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { throw Failure.unreadable }
        return result
    }

    static func jpeg(_ image: CGImage, crop: CGRect) throws -> Data {
        let rect = crop.intersection(full).applying(CGAffineTransform(scaleX: CGFloat(image.width),
                                                                      y: CGFloat(image.height))).integral
        guard !rect.isEmpty, let pixels = image.cropping(to: rect) else { throw Failure.unreadable }
        // Redraw into fresh sRGB pixels. Never forward the source container, EXIF, GPS or thumbnail.
        for edge in [sendEdge, 1600, 1280] {
            let scale = min(1, CGFloat(edge) / CGFloat(max(pixels.width, pixels.height)))
            let width = max(1, Int((CGFloat(pixels.width) * scale).rounded()))
            let height = max(1, Int((CGFloat(pixels.height) * scale).rounded()))
            guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw Failure.unreadable }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            canvas.setFillColor(gray: 1, alpha: 1)
            canvas.fill(bounds)
            canvas.interpolationQuality = .high
            canvas.draw(pixels, in: bounds)
            guard let rendered = canvas.makeImage() else { throw Failure.unreadable }
            for quality in [0.88, 0.8] {
                let bytes = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
                else { throw Failure.unreadable }
                CGImageDestinationAddImage(destination, rendered, [
                    kCGImageDestinationLossyCompressionQuality: quality
                ] as CFDictionary)
                guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable }
                if bytes.length <= byteLimit { return bytes as Data }
            }
        }
        throw Failure.tooLarge
    }
}
