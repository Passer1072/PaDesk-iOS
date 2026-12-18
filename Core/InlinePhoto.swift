import Foundation
#if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics
#endif

/// Only a small raster preview travels inside the existing sealed message. Never publish a URL or
/// send the original automatically. Build it from the same bytes we hash, not a second provider read.
enum InlinePhoto {
    static let byteLimit = 16_384
    static let base64Limit = ((byteLimit + 2) / 3) * 4
    static let sourceLimit = 32 * 1024 * 1024
    static func collect(name: String, size: Int) -> Data? {
        #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        guard (1...sourceLimit).contains(size), Kind.classify(URL(fileURLWithPath:name)) == .image else { return nil }
        var data = Data()
        data.reserveCapacity(size)
        return data
        #else
        return nil
        #endif
    }
    static func encode(_ data: Data?) -> String? {
        #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        guard let data, (1...sourceLimit).contains(data.count) else { return nil }
        return autoreleasepool {
            let props = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, props),
                  let type = CGImageSourceGetType(source),
                  ["public.jpeg", "public.png", "public.heic", "public.heif", "public.avif",
                   "org.webmproject.webp", "com.compuserve.gif", "com.microsoft.bmp"].contains(type as String),
                  let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, props) as? [CFString:Any],
                  let w = (meta[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let h = (meta[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  (1...16384).contains(w), (1...16384).contains(h), w*h <= 52_000_000,
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let size = min(384, max(w,h))
            let options: [CFString:Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:size,
                kCGImageSourceShouldCacheImmediately:true
            ]
            guard let original = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  original.width > 0, original.height > 0,
                  max(original.width,original.height) <= 384 else { return nil }
            // Re-rasterize to discard EXIF/GPS, embedded thumbnails, alpha and color profiles.
            for (edge, compression) in [(384,0.73), (288,0.58), (192,0.45), (128,0.4)] {
                let width = max(1,original.width * min(size,edge) / size)
                let height = max(1,original.height * min(size,edge) / size)
                guard let target = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,
                                             bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
                else { return nil }
                let rect = CGRect(x:0,y:0,width:width,height:height)
                target.setFillColor(gray:1,alpha:1)
                target.fill(rect)
                target.interpolationQuality = .high
                target.draw(original,in:rect)
                let jpeg = NSMutableData()
                guard let rendered = target.makeImage(),
                      let writer = CGImageDestinationCreateWithData(jpeg,UTType.jpeg.identifier as CFString,1,nil)
                else { return nil }
                CGImageDestinationAddImage(writer,rendered,
                    [kCGImageDestinationLossyCompressionQuality:compression] as CFDictionary)
                if CGImageDestinationFinalize(writer), (1...byteLimit).contains(jpeg.length) {
                    return (jpeg as Data).base64EncodedString()
                }
            }
            return nil
        }
        #else
        return nil
        #endif
    }
}
