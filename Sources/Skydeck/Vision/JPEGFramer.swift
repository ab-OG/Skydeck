import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// In-memory image pipeline: downscale → JPEG → base64 later. Nothing here
/// ever writes to disk.
enum JPEGFramer {
    struct EncodedFrame: Sendable, Equatable {
        var data: Data
        var width: Int
        var height: Int
    }

    /// Tiny grayscale fingerprint used for frame-diffing. 32 px wide keeps a
    /// full-screen comparison to a few hundred bytes of memory.
    struct Thumbnail: Sendable, Equatable {
        var width: Int
        var height: Int
        var luma: [UInt8]
    }

    static let thumbnailWidth = 32

    /// Downscales to at most `maxWidth` px wide (never upscales), preserving
    /// aspect ratio, then encodes JPEG at `quality` entirely in memory.
    static func encode(
        _ image: CGImage,
        maxWidth: Int,
        quality: Double
    ) -> (frame: EncodedFrame, thumbnail: Thumbnail)? {
        let sourceWidth = image.width
        let sourceHeight = image.height
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }

        let scale = min(1.0, Double(max(maxWidth, 64)) / Double(sourceWidth))
        let targetWidth = max(Int((Double(sourceWidth) * scale).rounded()), 1)
        let targetHeight = max(Int((Double(sourceHeight) * scale).rounded()), 1)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = context.makeImage() else { return nil }
        guard let thumbnail = thumbnail(from: scaled) else { return nil }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination,
            scaled,
            [kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.1), 1.0)] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }

        return (
            EncodedFrame(data: output as Data, width: targetWidth, height: targetHeight),
            thumbnail
        )
    }

    /// Downsamples to a 32-px-wide grayscale image and reads the pixels back.
    static func thumbnail(from image: CGImage) -> Thumbnail? {
        let width = thumbnailWidth
        let height = max(Int((Double(width) * Double(image.height) / Double(max(image.width, 1))).rounded()), 1)
        var buffer = [UInt8](repeating: 0, count: width * height)
        let success = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard success else { return nil }
        return Thumbnail(width: width, height: height, luma: buffer)
    }

    /// Mean absolute luminance difference, normalised to 0...1.
    static func changeScore(between previous: Thumbnail, and current: Thumbnail) -> Double {
        guard previous.width == current.width,
              previous.height == current.height,
              !previous.luma.isEmpty else { return 1.0 }
        let count = previous.luma.count
        var total = 0
        for index in 0..<count {
            let a = Int(previous.luma[index])
            let b = Int(current.luma[index])
            total += abs(a - b)
        }
        return Double(total) / (255.0 * Double(count))
    }
}
