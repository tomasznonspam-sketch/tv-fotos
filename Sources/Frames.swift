// Loading photos and producing the slideshow frames (holds, crossfades, fades to black).
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal

enum ImageLoader {
    /// Decodes a photo straight to the size it is shown at (ImageIO decodes JPEGs at a
    /// reduced scale), applying EXIF rotation. ~100-250 MB peak instead of the full image.
    static func load(_ url: URL, fitting w: Int, _ h: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return load(src, fitting: w, h)
    }

    static func load(_ src: CGImageSource, fitting w: Int, _ h: Int) -> CGImage? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var pw = props[kCGImagePropertyPixelWidth] as? Int,
              var ph = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&pw, &ph) }
        let scale = min(Double(w) / Double(pw), Double(h) / Double(ph), 1)
        return decode(src, maxSide: Int((Double(max(pw, ph)) * scale).rounded()))
    }

    /// Decodes with the longer side at most `maxSide` pixels, rotated upright.
    static func decode(_ src: CGImageSource, maxSide: Int) -> CGImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

/// Decoded photos are kept as textures on the graphics card. Core Image copies a CGImage
/// to the graphics card again for every frame it draws, which took most of the processor
/// time of a show; a texture is copied there once.
enum Surface {
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    /// The graphics card; nil on a Mac without Metal, where photos stay CGImages.
    static let device = MTLCreateSystemDefaultDevice()

    /// A Core Image context on the same graphics card as the textures.
    static func context(_ options: [CIContextOption: Any]) -> CIContext {
        device.map { CIContext(mtlDevice: $0, options: options) } ?? CIContext(options: options)
    }

    /// A new texture of the given size, filled in by `draw`, as a Core Image image.
    static func make(width: Int, height: Int, draw: (CGContext) -> Void) -> CIImage? {
        guard let device, width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: sRGB, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                                      | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        // The first row of a texture is the bottom one for Core Image: draw upside down.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        draw(ctx)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height,
                                                         mipmapped: false)
        d.usage = .shaderRead
        guard let bytes = ctx.data, let texture = device.makeTexture(descriptor: d) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes,
                        bytesPerRow: ctx.bytesPerRow)
        return CIImage(mtlTexture: texture, options: [.colorSpace: sRGB])
    }

    /// The photo alone, at its own size or resampled to another one.
    static func photo(_ cg: CGImage, width: Int, height: Int) -> CIImage? {
        make(width: width, height: height) { ctx in
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = width == cg.width && height == cg.height ? .none : .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// The photo centred on a black canvas.
    static func canvas(_ cg: CGImage, width: Int, height: Int) -> CIImage? {
        make(width: width, height: height) { ctx in
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let x = (CGFloat(width) - CGFloat(cg.width)) / 2, y = (CGFloat(height) - CGFloat(cg.height)) / 2
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: x.rounded(), y: y.rounded(), width: CGFloat(cg.width), height: CGFloat(cg.height)))
        }
    }

    /// True if the photo has no transparent parts.
    static func opaque(_ cg: CGImage) -> Bool {
        [.none, .noneSkipFirst, .noneSkipLast].contains(cg.alphaInfo)
    }
}

/// A photo centred on a black canvas of the output size, as a Core Image image.
func canvasImage(_ cg: CGImage?, _ w: Int, _ h: Int) -> CIImage {
    let rect = CGRect(x: 0, y: 0, width: w, height: h)
    let black = CIImage(color: .black).cropped(to: rect)
    guard let cg else { return black }
    if let canvas = Surface.canvas(cg, width: w, height: h) { return canvas }
    let img = CIImage(cgImage: cg)
    let x = (CGFloat(w) - img.extent.width) / 2, y = (CGFloat(h) - img.extent.height) / 2
    return img.transformed(by: CGAffineTransform(translationX: x.rounded(), y: y.rounded()))
        .composited(over: black).cropped(to: rect)
}

func dissolve(_ a: CIImage, _ b: CIImage, _ t: Double) -> CIImage {
    a.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: b, kCIInputTimeKey: t])
}

/// Timeline of one group: what to show at each frame, independent of the output device.
struct GroupTimeline {
    enum Slot { case current, next, black }
    enum Frame {
        case hold(Slot)                  // unchanged since the previous frame
        case blend(Slot, Slot, Double)   // from one to the other, progress 0..1
    }

    static let blackIn = 1.2, blackOut = 1.4, blackHold = 0.8

    let fps: Int
    let period: Double
    let fade: Double

    /// Frames for one photo, i.e. from the moment it is fully visible (or starts fading in
    /// as the first of its group) until the next photo is fully visible (or, after the
    /// last one, the screen is black).
    func frames(first: Bool, last: Bool) -> [Frame] {
        let n = { (s: Double) in Int((s * Double(fps)).rounded()) }
        var out: [Frame] = []
        var held = period
        if first {
            let f = n(Self.blackIn)
            for i in 0..<f { out.append(.blend(.black, .current, Double(i + 1) / Double(f))) }
            held -= Self.blackIn
        }
        let tail = last ? Self.blackOut : fade
        for _ in 0..<max(0, n(held - tail)) { out.append(.hold(.current)) }
        let f = n(tail)
        for i in 0..<f { out.append(.blend(.current, last ? .black : .next, Double(i + 1) / Double(f))) }
        if last { for _ in 0..<n(Self.blackHold) { out.append(.hold(.black)) } }
        return out
    }
}
