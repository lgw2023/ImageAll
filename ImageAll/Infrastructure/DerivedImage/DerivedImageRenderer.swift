import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Output admitted by the renderer after validating the encoded image.
struct DerivedImageEncodedArtifact: Equatable, Sendable {
    let bytes: Data
    let sha256: Data
    let storageFormat: DerivedImageStorageFormat
    let pixelWidth: Int
    let pixelHeight: Int

    var byteSize: Int64 { Int64(bytes.count) }

    fileprivate init(bytes: Data, format: DerivedImageStorageFormat, image: CGImage) {
        self.bytes = bytes
        sha256 = Data(SHA256.hash(data: bytes))
        storageFormat = format
        pixelWidth = image.width
        pixelHeight = image.height
    }
}

struct DerivedImageRenderer: Sendable {
    static var supportedSourceMediaTypes: Set<String> {
        ApprovedSourceMediaTypes.exactIdentifiers
    }

    static func isSupportedSourceMediaType(_ mediaType: String) -> Bool {
        ApprovedSourceMediaTypes.contains(mediaType)
    }

    private let cascade: MediaDecodeCascade

    init(cascade: MediaDecodeCascade = MediaDecodeCascade()) {
        self.cascade = cascade
    }

    private static let jpegQuality: CGFloat = 0.85
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Upper bound passed to ImageIO before aspect-fill/fit. Slightly above the
    /// final variant size so orientation + crop still have enough source pixels.
    static func thumbnailMaxPixelSize(for variant: DerivedImageVariant) -> Int {
        switch variant {
        case .gridSmall: return 512
        case .gridRegular: return 1_024
        case .gridOriginal: return 512
        case .preview: return 2_048
        }
    }

    func render(
        sourceBytes: Data,
        variant: DerivedImageVariant,
        expectedMediaType: String? = nil
    ) throws -> DerivedImageEncodedArtifact {
        let prepared = try cascade.preparedImageIOSource(
            sourceBytes: sourceBytes,
            expectedMediaType: expectedMediaType,
            maximumPixelSize: Self.thumbnailMaxPixelSize(for: variant),
            embeddedRAWOnly: true
        )
        let source = prepared.source
        let type = prepared.type
        let isCameraRaw = ApprovedSourceMediaTypes.isCameraRaw(type)
            || (expectedMediaType.map(ApprovedSourceMediaTypes.isCameraRaw) ?? false)
        let count = CGImageSourceGetCount(source)
        guard count > 0 else {
            throw DerivedImageError.derivedDecodeFailed
        }
        if !isCameraRaw, cascade.isAnimatedStaticDisallowed(source: source, type: type) {
            throw DerivedImageError.derivedDecodeFailed
        }
        let frameIndex = cascade.primaryFrameIndex(source: source, isCameraRaw: isCameraRaw)

        // A max output size does not bound RAW demosaicing memory. For large
        // RAW containers require an existing thumbnail; never force sensor decode.
        let properties = CGImageSourceCopyPropertiesAtIndex(source, frameIndex, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let smallRasterContainer = type == UTType.tiff.identifier
            && width > 0 && height > 0 && width <= 2_048 && height <= 2_048
        let requiresEmbeddedThumbnail = isCameraRaw && prepared.stage == .imageIO && !smallRasterContainer
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: !requiresEmbeddedThumbnail,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.thumbnailMaxPixelSize(for: variant),
        ]
        guard let oriented = CGImageSourceCreateThumbnailAtIndex(
            source,
            frameIndex,
            thumbOptions as CFDictionary
        ) else {
            throw DerivedImageError.derivedDecodeFailed
        }

        let sourceHasAlpha = sourceImageHasAlpha(source: source, index: frameIndex)

        let output: RasterizedImage
        switch variant {
        case .gridSmall:
            output = try aspectFill(image: oriented, targetWidth: 256, targetHeight: 256, inspectAlpha: sourceHasAlpha)
        case .gridRegular:
            output = try aspectFill(image: oriented, targetWidth: 512, targetHeight: 512, inspectAlpha: sourceHasAlpha)
        case .gridOriginal:
            output = try aspectFit(image: oriented, maxEdge: 512, inspectAlpha: sourceHasAlpha)
        case .preview:
            output = try aspectFit(image: oriented, maxEdge: 2048, inspectAlpha: sourceHasAlpha)
        }

        let format: DerivedImageStorageFormat = output.hasNonOpaqueAlpha ? .png : .jpeg
        return try encode(image: output.image, format: format)
    }

    func validateStoredBytes(
        _ bytes: Data,
        entry: DerivedImageCacheEntryRow
    ) throws -> Bool {
        guard Int64(bytes.count) == entry.byteSize else { return false }
        let digest = SHA256.hash(data: bytes)
        guard Data(digest) == entry.encodedSHA256 else { return false }
        return try decodesAsSingleImage(
            bytes,
            format: entry.storageFormat,
            width: entry.pixelWidth,
            height: entry.pixelHeight
        )
    }

    private func encode(image: CGImage, format: DerivedImageStorageFormat) throws -> DerivedImageEncodedArtifact {
        let data = NSMutableData()
        let uti = (format == .jpeg ? UTType.jpeg : UTType.png).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(data, uti, 1, nil) else {
            throw DerivedImageError.derivedEncodeFailed
        }
        if format == .jpeg {
            let props = [kCGImageDestinationLossyCompressionQuality: Self.jpegQuality] as CFDictionary
            CGImageDestinationAddImage(destination, image, props)
        } else {
            CGImageDestinationAddImage(destination, image, nil)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw DerivedImageError.derivedEncodeFailed
        }
        let bytes = data as Data
        guard try decodesAsSingleImage(bytes, format: format, width: image.width, height: image.height)
        else { throw DerivedImageError.derivedEncodeFailed }
        return DerivedImageEncodedArtifact(bytes: bytes, format: format, image: image)
    }

    private struct RasterizedImage {
        let image: CGImage
        let hasNonOpaqueAlpha: Bool
    }

    private func aspectFill(
        image: CGImage, targetWidth: Int, targetHeight: Int, inspectAlpha: Bool
    ) throws -> RasterizedImage {
        let srcWidth = CGFloat(image.width)
        let srcHeight = CGFloat(image.height)
        let scale = max(CGFloat(targetWidth) / srcWidth, CGFloat(targetHeight) / srcHeight)
        let drawWidth = srcWidth * scale
        let drawHeight = srcHeight * scale
        let x = (CGFloat(targetWidth) - drawWidth) / 2
        let y = (CGFloat(targetHeight) - drawHeight) / 2

        return try draw(
            image, width: targetWidth, height: targetHeight,
            in: CGRect(x: x, y: y, width: drawWidth, height: drawHeight), inspectAlpha: inspectAlpha
        )
    }

    private func aspectFit(image: CGImage, maxEdge: Int, inspectAlpha: Bool) throws -> RasterizedImage {
        let opaque = image.alphaInfo == .none || image.alphaInfo == .noneSkipFirst || image.alphaInfo == .noneSkipLast
        // Image I/O has already oriented and resized these pixels. The drawing
        // pass would copy them into another sRGB raster of the same dimensions.
        if !inspectAlpha, opaque, image.bitsPerComponent == 8, image.bitsPerPixel == 32,
           image.colorSpace == Self.sRGB, image.decode == nil,
           max(image.width, image.height) <= maxEdge
        {
            return RasterizedImage(image: image, hasNonOpaqueAlpha: false)
        }
        let srcWidth = CGFloat(image.width)
        let srcHeight = CGFloat(image.height)
        let srcMax = max(srcWidth, srcHeight)
        let scale = min(1, CGFloat(maxEdge) / srcMax)
        let targetWidth = max(1, Int((srcWidth * scale).rounded()))
        let targetHeight = max(1, Int((srcHeight * scale).rounded()))
        return try draw(
            image, width: targetWidth, height: targetHeight,
            in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight), inspectAlpha: inspectAlpha
        )
    }

    private func draw(
        _ image: CGImage, width: Int, height: Int, in rect: CGRect, inspectAlpha: Bool
    ) throws -> RasterizedImage {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw DerivedImageError.derivedEncodeFailed
        }
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        var hasNonOpaqueAlpha = false
        if inspectAlpha {
            guard let pixels = context.data else { throw DerivedImageError.derivedEncodeFailed }
            hasNonOpaqueAlpha = containsNonOpaqueAlpha(
                pixels, width: width, height: height, bytesPerRow: context.bytesPerRow
            )
        }
        guard let output = context.makeImage() else {
            throw DerivedImageError.derivedEncodeFailed
        }
        return RasterizedImage(image: output, hasNonOpaqueAlpha: hasNonOpaqueAlpha)
    }

    private func decodesAsSingleImage(
        _ bytes: Data,
        format: DerivedImageStorageFormat,
        width: Int,
        height: Int
    ) throws -> Bool {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else {
            return false
        }
        guard CGImageSourceGetCount(source) == 1 else { return false }
        let expectedUTI = (format == .jpeg ? UTType.jpeg : UTType.png).identifier
        guard (CGImageSourceGetType(source) as String?) == expectedUTI else { return false }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        return image.width == width && image.height == height
    }

    private func sourceImageHasAlpha(source: CGImageSource, index: Int) -> Bool {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return false
        }
        if let hasAlpha = properties[kCGImagePropertyHasAlpha] as? Bool {
            return hasAlpha
        }
        if let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any],
           let hasAlpha = png["HasAlpha" as CFString] as? Bool
        {
            return hasAlpha
        }
        return false
    }

    private func containsNonOpaqueAlpha(
        _ pixels: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int
    ) -> Bool {
        // The drawing context stores 8-bit premultiplied RGBA. Test every
        // alpha byte in its buffer, including any pixels after the last vector.
        typealias Pixels = SIMD4<UInt64>
        let alphaMask = Pixels(repeating: UInt64(0xff00_0000_ff00_0000).littleEndian)
        let vectorSize = MemoryLayout<Pixels>.size
        let rowSize = width * 4
        let vectorEnd = rowSize - rowSize % vectorSize
        for index in 0 ..< height {
            let row = pixels.advanced(by: index * bytesPerRow)
            for offset in stride(from: 0, to: vectorEnd, by: vectorSize) {
                if row.loadUnaligned(fromByteOffset: offset, as: Pixels.self) & alphaMask != alphaMask {
                    return true
                }
            }
            for offset in stride(from: vectorEnd + 3, to: rowSize, by: 4) {
                if row.load(fromByteOffset: offset, as: UInt8.self) != .max { return true }
            }
        }
        return false
    }
}

extension DerivedImageRenderer {
    static func outputHasMetadata(from bytes: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else {
            return false
        }
        if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any], !exif.isEmpty {
            return true
        }
        if properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] != nil { return true }
        if properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] != nil { return true }
        return false
    }
}
