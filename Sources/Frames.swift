// Loading photos and producing the slideshow frames (holds, crossfades, fades to black).
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO

enum ImageLoader {
    /// Decodes a photo straight to the size it is shown at (ImageIO decodes JPEGs at a
    /// reduced scale), applying EXIF rotation. ~100-250 MB peak instead of the full image.
    static func load(_ url: URL, fitting w: Int, _ h: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var pw = props[kCGImagePropertyPixelWidth] as? Int,
              var ph = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&pw, &ph) }
        let scale = min(Double(w) / Double(pw), Double(h) / Double(ph), 1)
        let maxSide = Int((Double(max(pw, ph)) * scale).rounded())
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

/// A photo centred on a black canvas of the output size, as a Core Image image.
func canvasImage(_ cg: CGImage?, _ w: Int, _ h: Int) -> CIImage {
    let rect = CGRect(x: 0, y: 0, width: w, height: h)
    let black = CIImage(color: .black).cropped(to: rect)
    guard let cg else { return black }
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
    enum Frame {
        case hold(Int)                 // photo index, unchanged since the previous frame
        case blend(Int, Int, Double)   // photo a -> photo b (or -1 = black), progress 0..1
    }

    static let blackIn = 1.2, blackOut = 1.4, blackHold = 0.8

    let count: Int
    let fps: Int
    let period: Double
    let fade: Double

    /// Frames for photo k, i.e. from the moment it is fully visible (or starts fading in)
    /// until the next photo is fully visible.
    func frames(for k: Int) -> [Frame] {
        let n = { (s: Double) in Int((s * Double(fps)).rounded()) }
        var out: [Frame] = []
        let last = k == count - 1
        var held = period
        if k == 0 {
            let f = n(Self.blackIn)
            for i in 0..<f { out.append(.blend(-1, 0, Double(i + 1) / Double(f))) }
            held -= Self.blackIn
        }
        let tail = last ? Self.blackOut : fade
        for _ in 0..<max(0, n(held - tail)) { out.append(.hold(k)) }
        let f = n(tail)
        for i in 0..<f { out.append(.blend(k, last ? -1 : k + 1, Double(i + 1) / Double(f))) }
        if last { for _ in 0..<n(Self.blackHold) { out.append(.hold(-1)) } }
        return out
    }
}
