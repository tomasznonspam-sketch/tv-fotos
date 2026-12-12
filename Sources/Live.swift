// Moving photos: short clips made beforehand from chosen photos by a separate tool
// (see docs/moving-photos.md). A photo with a clip comes in as usual, then, before the
// move to the next photo, what moves in it comes alive. Only the moving parts come from
// the clip, through a soft mask; the rest stays the sharp photo.
//
// The clip folder holds index.json:
//   {"photos": {"/path/photo.jpg": {"clip": "x.mov", "mask": "x-maska.png", "fps": 24,
//               "frames": 121, "width": 1152, "height": 768, "crop": [x, y, w, h], "mtime": 1712345678}}}
// crop is the part of the upright photo the clip shows, 0...1 from the top left.
import AVFoundation
import CoreImage
import Foundation
import ImageIO

final class LiveClips {
    static let shared = LiveClips()

    struct Entry: Decodable {
        let clip: String
        let mask: String
        let fps: Double
        let frames: Int
        let crop: [Double]
        let mtime: Double?
    }
    private struct IndexFile: Decodable { let photos: [String: Entry] }

    private let lock = NSLock()
    private var folder: URL?
    private var entries: [String: Entry] = [:]
    private var indexDate: Date?
    private var checked = Date.distantPast

    /// The clip folder, or nil for no moving photos.
    func use(_ ref: FolderRef?) {
        lock.lock(); defer { lock.unlock() }
        folder = ref?.resolve()
        entries = [:]; indexDate = nil; checked = .distantPast
        reload()
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; reload(); return entries.count }

    /// Reads index.json again when it changed; at most once a minute, as clips are added
    /// while the show runs.
    private func reload() {
        guard let folder, Date().timeIntervalSince(checked) > 60 else { return }
        checked = Date()
        let url = folder.appendingPathComponent("index.json")
        let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard date != indexDate else { return }
        indexDate = date
        if let d = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(IndexFile.self, from: d) {
            entries = f.photos
            appLog("moving photos: \(entries.count) clips in \(folder.path)")
        } else {
            entries = [:]
            appLog("moving photos: no readable index.json in \(folder.path)")
        }
    }

    /// The clip of a photo, if there is one and the photo has not changed since it was made.
    func clip(for photo: URL) -> LiveClip? {
        lock.lock()
        reload()
        let e = entries[photo.path], folder = folder
        lock.unlock()
        guard let e, let folder, e.crop.count == 4, e.frames > 0, e.fps > 0 else { return nil }
        if let m = e.mtime, let d = (try? FileManager.default.attributesOfItem(atPath: photo.path))?[.modificationDate] as? Date,
           abs(d.timeIntervalSince1970.rounded(.down) - m.rounded(.down)) > 1 {
            return nil   // edited since: the clip would no longer match
        }
        let c = e.crop
        return LiveClip(url: folder.appendingPathComponent(e.clip), maskURL: folder.appendingPathComponent(e.mask),
                        fps: e.fps, frames: e.frames,
                        crop: CGRect(x: c[0], y: 1 - c[1] - c[3], width: c[2], height: c[3]))
    }
}

/// One clip, decoded frame by frame as the show goes forward; one frame in memory.
final class LiveClip {
    let fps: Double, frames: Int
    /// The part of the photo the clip shows, 0...1, Core Image coordinates (from the bottom left).
    let crop: CGRect
    var duration: Double { Double(frames) / fps }
    /// The clip's motion fades in over this long, so the photo does not jump when it starts.
    static let rampIn = 0.4

    private let url: URL, maskURL: URL
    private let lock = NSLock()
    private var prepared = false
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var mask: CIImage?
    private var current: CIImage?
    private var index = -1

    init(url: URL, maskURL: URL, fps: Double, frames: Int, crop: CGRect) {
        self.url = url
        self.maskURL = maskURL
        self.fps = fps
        self.frames = frames
        self.crop = crop
    }

    /// Opens the clip and loads the mask; call ahead of time on a background queue.
    func prepare() {
        lock.lock(); defer { lock.unlock() }
        guard !prepared else { return }
        prepared = true
        if let src = CGImageSourceCreateWithURL(maskURL as CFURL, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            mask = Surface.photo(cg, width: cg.width, height: cg.height) ?? CIImage(cgImage: cg)
        }
        let asset = AVURLAsset(url: url)
        let done = DispatchSemaphore(value: 0)
        var track: AVAssetTrack?
        Task {
            track = try? await asset.loadTracks(withMediaType: .video).first
            done.signal()
        }
        done.wait()
        guard let track, let r = try? AVAssetReader(asset: asset) else {
            appLog("moving photos: cannot open \(url.lastPathComponent)")
            return
        }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        o.alwaysCopiesSampleData = false
        guard r.canAdd(o) else { return }
        r.add(o)
        guard r.startReading() else { appLog("moving photos: cannot read \(url.lastPathComponent)"); return }
        reader = r
        output = o
    }

    /// Frame k of the clip (or the last one it has), decoding forward to it.
    private func frame(_ k: Int) -> (CIImage, Int)? {
        while index < k, let o = output {
            guard let sample = o.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(sample) else {
                output = nil; reader = nil   // the end: keep showing the last frame
                break
            }
            // The clip carries the photo's sRGB values; read them as such so the clip
            // and the photo match exactly where they meet.
            current = CIImage(cvPixelBuffer: pb, options: [.colorSpace: Surface.sRGB])
            index += 1
        }
        return current.map { ($0, index) }
    }

    /// The photo with the clip s seconds in, over `base`, where the photo fills `rect`.
    /// key changes whenever the picture does. nil before the clip starts or if it cannot be read.
    func composite(over base: CIImage, photoRect rect: CGRect, at s: Double) -> (image: CIImage, key: Int)? {
        guard s > 0 else { return nil }
        prepare()
        lock.lock(); defer { lock.unlock() }
        guard let mask, let (f, k) = frame(min(frames - 1, Int(s * fps))) else { return nil }
        let r = CGRect(x: rect.minX + crop.minX * rect.width, y: rect.minY + crop.minY * rect.height,
                       width: crop.width * rect.width, height: crop.height * rect.height)
        func place(_ img: CIImage) -> CIImage {
            img.transformed(by: CGAffineTransform(scaleX: r.width / img.extent.width, y: r.height / img.extent.height)
                .concatenating(CGAffineTransform(translationX: r.minX, y: r.minY)))
        }
        var m = place(mask)
        let ramp = min(1, s / Self.rampIn)
        if ramp < 1 {
            let v = CIVector(x: ramp, y: 0, z: 0, w: 0)
            m = m.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": v, "inputGVector": CIVector(x: 0, y: ramp, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: ramp, w: 0)])
        }
        let out = place(f).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: m,
        ]).cropped(to: base.extent)
        return (out, ramp < 1 ? -1000 - Int(ramp * 1000) : k)
    }

    /// When the clip starts in a photo's turn: it ends just before the move to the next
    /// photo, or starts soon after the photo is in if the hold is shorter than the clip.
    func start(hold: Double) -> Double {
        max(0.3, hold - duration - 0.3)
    }
}
