import Accelerate
import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Hardware-Accelerated Apple Silicon Image Encoder & Rescaler
// Zero intermediate TIFF copies: CGImage -> (optional vImage AMX/NEON rescale) -> CGImageDestination (HEIC / JPEG / PNG)

public enum FastImageFormat: String, Sendable {
    case heic
    case jpeg
    case png

    public static func parse(_ raw: String?) -> FastImageFormat {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "heic", "heif": return .heic
        case "jpg", "jpeg": return .jpeg
        case "png": return .png
        default: return .jpeg // Default fast & universal for AI vision + disk
        }
    }

    public var utType: CFString {
        switch self {
        case .heic: return UTType.heic.identifier as CFString
        case .jpeg: return UTType.jpeg.identifier as CFString
        case .png: return UTType.png.identifier as CFString
        }
    }

    public var fileExtension: String {
        switch self {
        case .heic: return "heic"
        case .jpeg: return "jpg"
        case .png: return "png"
        }
    }

    public var mimeType: String {
        switch self {
        case .heic: return "image/heic"
        case .jpeg: return "image/jpeg"
        case .png: return "image/png"
        }
    }
}

public enum FastImageEncoder {
    /// Extracts CGImage directly from NSImage without allocating an uncompressed TIFF buffer.
    @MainActor
    public static func extractCGImage(from image: NSImage) -> CGImage? {
        var rect = NSRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// Encodes a CGImage directly to HEIC / JPEG / PNG via Apple ImageIO hardware pipeline.
    /// Optionally rescales down using Accelerate vImage (AMX/NEON SIMD) if maxWidth is specified.
    public static func encode(
        cgImage: CGImage,
        format: FastImageFormat,
        quality: Double = 0.78,
        maxWidth: Int? = nil
    ) -> Data? {
        let sourceImage: CGImage
        if let maxWidth, maxWidth > 0, cgImage.width > maxWidth,
           let scaled = rescaleVImage(cgImage, targetWidth: maxWidth) {
            sourceImage = scaled
        } else {
            sourceImage = cgImage
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, format.utType, 1, nil) else {
            return nil
        }

        var options: [CFString: Any] = [:]
        switch format {
        case .heic, .jpeg:
            options[kCGImageDestinationLossyCompressionQuality] = max(0.1, min(quality, 1.0))
            options[kCGImageDestinationOptimizeColorForSharing] = true
        case .png:
            options[kCGImageDestinationOptimizeColorForSharing] = true
        }

        CGImageDestinationAddImage(dest, sourceImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return mutableData as Data
    }

    /// Hardware-accelerated Accelerate/vImage Lanczos-free high-speed bilinear/box rescale.
    public static func rescaleVImage(_ image: CGImage, targetWidth: Int) -> CGImage? {
        guard targetWidth > 0, image.width > 0, image.height > 0 else { return nil }
        let ratio = Double(targetWidth) / Double(image.width)
        let targetHeight = max(1, Int((Double(image.height) * ratio).rounded()))

        guard let format = vImage_CGImageFormat(
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            colorSpace: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            renderingIntent: .defaultIntent
        ) else {
            return nil
        }

        guard let srcBuf = try? vImage_Buffer(cgImage: image, format: format) else {
            return nil
        }
        defer { srcBuf.free() }

        guard var dstBuf = try? vImage_Buffer(width: targetWidth, height: targetHeight, bitsPerPixel: 32) else {
            return nil
        }
        defer { dstBuf.free() }

        var src = srcBuf
        let err = vImageScale_ARGB8888(&src, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
        guard err == kvImageNoError else { return nil }
        return try? dstBuf.createCGImage(format: format)
    }
}
