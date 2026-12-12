// "Lens" transitions, after the home page of fo-to.dk. The current photo fills the screen.
// The photos still to come wait as thumbnails in a band along the screen edges, coming
// out of black, and drift slowly inwards, growing smoothly towards the size of the next
// photo, and the smaller they are, the more transparent. The next photo waits large behind
// the current one and in the move only grows the last bit to the full screen, while the
// shown photo shrinks a little and melts into black. A large photo has a black background
// under it, which hides the photos behind while it fills the screen.
//
// Every photo travels on one conveyor: photo i is `i - tau` steps from the centre
// (positive = still to come), and tau grows by one step per photo. The conveyor runs
// across groups, so the next group's photos are already waiting at the edges while the
// current group ends, and no photo has to be repeated to fill the edges.
//
// Calm on purpose: the photos at the edges move slowly and evenly the whole time; only
// the photos near the centre speed up and slow down with each move.
import CoreGraphics
import CoreImage
import Foundation
import ImageIO

enum TransitionStyle: String, Codable, CaseIterable { case dissolve, lens }

enum Lens {
    /// Photos waiting at the edges, besides the next one.
    static let waitingCount = 16.0
    static var waitingMax: Double { 1 + waitingCount }
    /// The next photo: this part of the full size.
    static let nextSize = 0.5
    /// The next photo waits at a random place: this far towards the edge, in its own
    /// random direction. At most 1 - nextSize, so it stays whole on the screen.
    static let nextReach = 0.15...0.5
    /// The waiting photos gather in a band from `bandInner` to `bandOuter` of the way to
    /// the edge; they reach the band this many steps before their turn.
    static let bandInner = 0.76, bandOuter = 0.9, bandFrom = 4.0
    /// Thumbnails grow from `farSize` at the far end towards `nextSize`, gaining most of
    /// it over the last `growSteps` steps.
    static let farSize = 0.17, growSteps = 3.0
    /// Thumbnails are the more transparent the smaller they are: this opacity at the far
    /// end, full opacity at the size of the next photo.
    static let farAlpha = 0.75   // 25% transparent

    /// The black background under a large photo, which hides the photos behind it: it
    /// comes in as the photo grows from the next photo's size to the full screen, and
    /// goes out at the same pace as the photo shrinks away again.
    static func matte(size g: Double) -> Double {
        min(1, max(0, (g - nextSize) / (1 - nextSize)))
    }

    /// A shown photo melts into black where it is, shrinking to `leaveSize` and drifting
    /// `leaveDrift` towards its side.
    static let leaveSize = nextSize, leaveDrift = 0.08
    /// While a photo fills the screen the photos near it move this many steps; the
    /// photo in the centre stays still.
    static let holdDrift = 0.1
    /// A photo is loaded at full size from this many steps before its turn. It is drawn
    /// at full size from 1.2 steps, so this leaves more than half a photo's time to
    /// decode it, and at most three full-size photos are in memory.
    static let fullFrom = 1.8

    static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// A photo still to come, u steps before its turn: distance towards the edge, size
    /// and opacity.
    static func coming(_ u: Double, near: Double) -> (reach: Double, size: Double, alpha: Double) {
        let size = u <= 1 ? 1 - (1 - nextSize) * u : farSize + (nextSize - farSize) * exp(-(u - 1) / growSteps)
        let reach: Double
        if u <= 1 {
            reach = near * u
        } else if u <= bandFrom {
            reach = near + (bandInner - near) * smooth(1, bandFrom, u)
        } else {
            reach = bandInner + (bandOuter - bandInner) * (u - bandFrom) / (waitingMax - bandFrom)
        }
        let small = u <= 1 ? 1 : farAlpha + (1 - farAlpha) * max(0, (size - farSize) / (nextSize - farSize))
        return (reach, size, small * smooth(waitingMax, waitingMax - 1, u))   // comes out of black
    }

    /// A shown photo, q = 0...1 of its way out.
    static func leaving(_ q: Double) -> (reach: Double, size: Double, alpha: Double) {
        let k = smooth(0, 1, q)
        return (leaveDrift * k, 1 - (1 - leaveSize) * k, 1 - smooth(0.05, 1, q))
    }

    /// A point of the unit disc onto the square -1...1, so the photos use the whole screen,
    /// corners included (the same mapping as on fo-to.dk).
    static func diskToSquare(_ u: Double, _ v: Double) -> (Double, Double) {
        let r8 = 2 * 2.0.squareRoot()
        func side(_ a: Double, _ b: Double) -> Double {
            let base = 2 + a * a - b * b
            return (max(0, base + r8 * a).squareRoot() - max(0, base - r8 * a).squareRoot()) / 2
        }
        return (side(u, v), side(v, u))
    }

    /// Conveyor position at time t near the centre: a hold with the photo still, then the
    /// move to the next photo, which starts and ends slowly.
    static func tau(_ t: Double, period: Double, transition: Double) -> Double {
        let hold = max(0.5, period - transition), move = period - hold
        let d = holdDrift / 2
        let n = (t / period).rounded(.down), u = t - n * period
        let slow = holdDrift / hold
        if u < hold { return n - d + slow * u }
        let x = (u - hold) / move
        let rest = 1 - holdDrift - slow * move
        return n + d + slow * (u - hold) + rest * (x - sin(2 * .pi * x) / (2 * .pi))
    }

    /// The same conveyor at an even pace, for the photos at the edges.
    static func evenTau(_ t: Double, period: Double) -> Double {
        t / period - holdDrift / 2
    }

    /// The shown photo shrinks away and the next one grows to the full screen, and the
    /// two overlap by `overlap` seconds: the next one starts growing that long before
    /// the shown one is gone. Both take the same time; each starts and ends slowly.
    static let overlap = 2.5

    /// Steps from the centre of the shown photo (index n of the period) and the next
    /// one, from the time into the period.
    static func inTurn(_ x: Double, period: Double, transition: Double) -> (shown: Double, next: Double) {
        let hold = max(0.5, period - transition), move = period - hold
        let e = x - hold
        if e < 0 { return (0, 1) }
        let o = min(overlap, 0.8 * move), each = (move + o) / 2
        return (-smooth(0, each, e), 1 - smooth(move - each, move, e))
    }

    /// Steps from the centre, with the hold zone removed, so the centre photo stays still.
    static func steps(_ s: Double) -> Double {
        let d = holdDrift / 2, a = abs(s)
        let m = a >= 1 ? a : max(0, a - d) / (1 - d)
        return s < 0 ? -m : m
    }
}

/// One photo on the conveyor: small copies for the edges, the full size near the centre.
/// All of them are textures on the graphics card (see `Surface`).
final class LensPhoto {
    let folder: String
    var inAngle = 0.0, outAngle = 0.0
    /// How far from the centre it waits as the next photo.
    var nearReach = 0.3
    /// Size in output pixels when the photo fills the screen.
    let fit: CGSize
    /// 1/2 and 1/4 of `fit`. A waiting photo is never smaller than `Lens.farSize` (about
    /// 1/6), so smaller copies would never be used.
    let levels: [CIImage]
    /// No transparent parts, so it hides what is behind it.
    let opaque: Bool
    /// Its moving-photo clip, if it has one.
    let live: LiveClip?
    private let url: URL
    private var full: CIImage?
    private var fullRequested = false
    private let fullReady = DispatchSemaphore(value: 0)

    private init(url: URL, folder: String, fit: CGSize, levels: [CIImage], opaque: Bool, live: LiveClip?) {
        self.url = url
        self.live = live
        self.folder = folder
        self.fit = fit
        self.levels = levels
        self.opaque = opaque
    }

    /// Decodes the small copies; nil if it is not a readable photo. The file is decoded
    /// once at half size, and the quarter size is made from that. It is read again for
    /// the full size when the photo nears the centre.
    static func load(_ url: URL, folder: String, width: Int, height: Int) -> LensPhoto? {
        guard let data = try? Data(contentsOf: url),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var pw = props[kCGImagePropertyPixelWidth] as? Int,
              var ph = props[kCGImagePropertyPixelHeight] as? Int, pw > 0, ph > 0 else { return nil }
        if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&pw, &ph) }
        let scale = min(Double(width) / Double(pw), Double(height) / Double(ph), 1)
        let fit = CGSize(width: Double(pw) * scale, height: Double(ph) * scale)
        guard let half = ImageLoader.decode(src, maxSide: max(16, Int(max(fit.width, fit.height) / 2))) else { return nil }
        let l0 = Surface.photo(half, width: half.width, height: half.height) ?? CIImage(cgImage: half)
        let l1 = Surface.photo(half, width: max(1, half.width / 2), height: max(1, half.height / 2)) ?? l0
        return LensPhoto(url: url, folder: folder, fit: fit, levels: [l0, l1], opaque: Surface.opaque(half),
                         live: LiveClips.shared.clip(for: url))
    }

    /// Starts decoding the full size on `queue`, once.
    func requestFull(on queue: DispatchQueue) {
        guard !fullRequested else { return }
        fullRequested = true
        queue.async { [self] in
            autoreleasepool {
                if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                   let cg = ImageLoader.decode(src, maxSide: Int(max(fit.width, fit.height).rounded())) {
                    full = Surface.photo(cg, width: cg.width, height: cg.height) ?? CIImage(cgImage: cg)
                }
            }
            fullReady.signal()
            live?.prepare()
        }
    }

    /// The full size (waits for it), or the largest small copy if decoding failed.
    func fullImage(on queue: DispatchQueue) -> CIImage {
        requestFull(on: queue)
        fullReady.wait(); fullReady.signal()
        return full ?? levels[0]
    }
}

/// Produces the frames of a lens show. frame(at:) must be called with growing times
/// from one thread; photos load on background threads.
final class LensShow {
    let width: Int, height: Int
    var onGroup: ((String) -> Void)?
    private let library: PhotoLibrary
    private let period: Double, transition: Double
    private let black: CIImage
    private let lock = NSCondition()
    private var photos: [Int: LensPhoto] = [:]
    private var loaded = 0          // photos 0..<loaded are in `photos` (or forgotten)
    private var wanted = 0
    private var stopped = false
    private(set) var exhausted = false
    private var upcoming: [(URL, String)] = []
    private var lastIn = Double.random(in: 0..<(2 * .pi))
    private var shownFolder: String?
    private var arrived: [Int: Double] = [:]   // frame time each photo was first drawn
    private var lastMarks: [Mark]?
    /// True if the frame just made shows exactly what the one before did (a photo filling
    /// the screen, with everything else hidden behind it), so it need not be drawn again.
    private(set) var unchanged = false
    private let fullQueue = DispatchQueue(label: "lens-full", qos: .userInitiated)

    static let fadeIn = 1.2

    init(library: PhotoLibrary, width: Int, height: Int, period: Double, transition: Double) {
        self.library = library
        self.width = width
        self.height = height
        self.period = period
        self.transition = transition
        black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let t = Thread { [weak self] in self?.loadLoop() }
        t.qualityOfService = .userInitiated
        t.start()
    }

    func stop() {
        lock.lock(); stopped = true; lock.broadcast(); lock.unlock()
    }

    // MARK: loading

    private func loadLoop() {
        var failures = 0
        while true {
            lock.lock()
            while !stopped && loaded >= wanted { lock.wait() }
            if stopped { lock.unlock(); return }
            lock.unlock()
            if upcoming.isEmpty {
                guard let g = library.nextGroup() else { finish(); return }
                upcoming = g.photos.map { ($0, g.folder) }
            }
            let (url, folder) = upcoming.removeFirst()
            let photo: LensPhoto? = autoreleasepool {
                LensPhoto.load(url, folder: folder, width: width, height: height)
            }
            guard let photo else {
                failures += 1
                appLog("lens: cannot read \(url.lastPathComponent)")
                if failures >= 50 { finish(); return }
                continue
            }
            failures = 0
            pickAngles(photo)
            lock.lock()
            photos[loaded] = photo
            loaded += 1
            lock.broadcast()
            lock.unlock()
        }
    }

    private func finish() {
        lock.lock(); exhausted = true; lock.broadcast(); lock.unlock()
    }

    /// Each photo comes from about a golden angle (137.5°) further round than the one
    /// before, with some randomness, so the waiting photos spread around all edges
    /// instead of piling up on one side.
    private func pickAngles(_ p: LensPhoto) {
        let deg = Double.pi / 180
        p.inAngle = (lastIn + (137.5 + Double.random(in: -25...25)) * deg).truncatingRemainder(dividingBy: 2 * .pi)
        p.outAngle = Double.random(in: 0..<(2 * .pi))
        p.nearReach = Double.random(in: Lens.nextReach)
        lastIn = p.inAngle
    }

    /// Photo i; waits for it to load only if `wait` (photos near the centre), so the
    /// show starts at once and photos still loading join later at the edges.
    /// nil once no more photos come, or while a far photo is still loading.
    private func photo(_ i: Int, wait: Bool) -> LensPhoto? {
        lock.lock(); defer { lock.unlock() }
        if wanted <= i { wanted = i + 1; lock.broadcast() }
        while wait && loaded <= i && !exhausted && !stopped { lock.wait() }
        return photos[i]
    }

    private func want(upTo i: Int) {
        lock.lock()
        if wanted < i { wanted = i; lock.broadcast() }
        lock.unlock()
    }

    private func forget(below i: Int) {
        lock.lock()
        for k in photos.keys where k < i { photos[k] = nil }
        lock.unlock()
    }

    // MARK: drawing

    /// What one layer shows, to tell whether two frames are the same picture.
    private struct Mark: Equatable {
        let photo: Int            // index on the conveyor
        let level: Int            // -1 full size, 0 and 1 the small copies, 9 the black background
        let rect: CGRect
        let alpha: Double
        let live: Int             // frame of the moving-photo clip, -1 without
    }

    private struct Layer {
        let order: Double         // drawing order from the top: leaving photo, then by turn
        let img: CIImage
        let rect: CGRect
        let opaque: Bool
        let mark: Mark
    }

    /// The photo, and under it its black background while it is large.
    /// u: steps from the centre, negative while the photo leaves.
    /// live: seconds into the photo's clip, for the shown photo.
    private func layers(_ p: LensPhoto, index: Int, _ u: Double, fade: Double, live: Double? = nil) -> [Layer] {
        let r: Double, g: Double, angle: Double
        var alpha: Double
        if u < 0 {
            guard u > -1 else { return [] }
            (r, g, alpha) = Lens.leaving(-u)
            angle = p.outAngle
        } else {
            (r, g, alpha) = Lens.coming(u, near: p.nearReach)
            angle = p.inAngle
        }
        let w = p.fit.width * g, h = p.fit.height * g
        alpha *= fade
        if alpha < 0.005 || w < 2 || h < 2 { return [] }
        let (rx, ry) = Lens.diskToSquare(r * cos(angle), r * sin(angle))
        var source: CIImage, level: Int
        var liveKey = -1
        if u < 1.2 {   // the shown photo and the next one; the rest are smaller
            (source, level) = (p.fullImage(on: fullQueue), -1)
            if let s = live, let clip = p.live, let c = clip.composite(over: source, photoRect: source.extent, at: s) {
                (source, liveKey) = (c.image, c.key)
            }
        } else {
            // The smallest copy that is still at least as big as the photo on screen.
            level = min(p.levels.count - 1, max(0, Int((log2(1 / g)).rounded(.down)) - 1))
            source = p.levels[level]
        }
        let cx = Double(width) / 2, cy = Double(height) / 2
        var x = cx + cx * rx - w / 2, y = cy + cy * ry - h / 2
        if u == 0 { x = x.rounded(); y = y.rounded() }    // sharp while it fills the screen
        var img = source
            .transformed(by: CGAffineTransform(scaleX: w / source.extent.width, y: h / source.extent.height))
            .transformed(by: CGAffineTransform(translationX: x, y: y))
        if alpha < 0.999 {
            img = img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha)])
        }
        let order = u < 0 ? -1 : u
        let rect = CGRect(x: x, y: y, width: w, height: h)
        var out = [Layer(order: order, img: img, rect: rect, opaque: alpha >= 0.999 && p.opaque,
                         mark: Mark(photo: index, level: level, rect: rect, alpha: alpha, live: liveKey))]
        let m = Lens.matte(size: g)
        if m > 0.002 {
            var matte = black
            if m < 0.999 {
                matte = matte.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: m)])
            }
            out.append(Layer(order: order + 1e-4, img: matte, rect: black.extent, opaque: m >= 0.999,
                             mark: Mark(photo: index, level: 9, rect: black.extent, alpha: m, live: -1)))
        }
        return out
    }

    func frame(at t: Double) -> CIImage {
        let near = Lens.tau(t, period: period, transition: transition)
        let even = Lens.evenTau(t, period: period)
        let hi = Int((even + Lens.waitingMax).rounded(.up)) + 1
        // Photo n is the shown one; the ones before it are gone from the screen for good.
        let n = max(0, Int((t / period).rounded(.down)))
        forget(below: n)
        for k in arrived.keys where k < n { arrived[k] = nil }
        want(upTo: hi + 3)
        var items: [Layer] = []
        let turn = Lens.inTurn(t - Double(n) * period, period: period, transition: transition)
        for i in n...max(n, hi) {
            // Near the centre the photos follow the moves; at the edges they drift evenly.
            let sNear = Double(i) - near, sEven = Double(i) - even
            let s = sNear + (sEven - sNear) * Lens.smooth(1.5, 2.5, sEven)
            guard s > -1, s <= Lens.waitingMax, let p = photo(i, wait: s < 2.5) else { continue }
            if s < Lens.fullFrom { p.requestFull(on: fullQueue) }
            // A photo that arrives late, already inside the edge band, comes out of black.
            if arrived[i] == nil { arrived[i] = s < 2.5 ? -.infinity : t }
            let fade = Lens.smooth(0, 1.5, t - arrived[i]!)
            let u = i == n ? turn.shown : i == n + 1 ? turn.next : Lens.steps(s)
            // The shown photo comes alive before the move to the next one (moving photos).
            var live: Double?
            if i == n, let clip = p.live {
                let hold = max(0.5, period - transition)
                live = t - Double(n) * period - clip.start(hold: hold)
            }
            items += layers(p, index: i, u, fade: fade, live: live)
        }
        lock.lock(); let centrePhoto = photos[max(n, Int(near.rounded()))]; lock.unlock()
        if let p = centrePhoto, p.folder != shownFolder {
            shownFolder = p.folder
            onGroup?(p.folder)
        }
        // From the top: the photo melting away, then the photos by their turn, each large
        // one with its black background right under it. Photos
        // hidden behind an opaque one above are left out: while a photo fills the screen
        // most of the others are, and 4K has to be drawn 50 times a second.
        items.sort { $0.order < $1.order }
        var covers: [CGRect] = []
        var visible: [CIImage] = []
        var marks: [Mark] = []
        for l in items {
            if covers.contains(where: { $0.insetBy(dx: -0.5, dy: -0.5).contains(l.rect) }) { continue }
            visible.append(l.img)
            marks.append(l.mark)
            if l.opaque { covers.append(l.rect) }
        }
        var out = black
        for img in visible.reversed() { out = img.composited(over: out) }
        out = out.cropped(to: black.extent)
        let fadingIn = t < Self.fadeIn
        if fadingIn { out = dissolve(black, out, Lens.smooth(0, Self.fadeIn, t)) }
        unchanged = !fadingIn && marks == lastMarks
        lastMarks = fadingIn ? nil : marks
        return out
    }
}
