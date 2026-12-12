// Slideshow on one of the Mac's own displays (built-in, monitor or projector).
import AppKit
import CoreImage
import CoreVideo
import QuartzCore

private final class ShowWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class ScreenShow {
    let screen: NSScreen
    let settings: Settings
    let library: PhotoLibrary
    var onGroup: ((String) -> Void)?
    var onEnd: (() -> Void)?
    private var window: NSWindow?
    private var layers: [CALayer] = []
    private var front = 0
    private var stopped = false
    private var monitor: Any?

    init(screen: NSScreen, settings: Settings, library: PhotoLibrary) {
        self.screen = screen
        self.settings = settings
        self.library = library
    }

    func start() {
        let w = ShowWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
        w.level = .screenSaver
        w.backgroundColor = .black
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let v = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        for _ in 0..<2 {
            let l = CALayer()
            l.frame = v.bounds
            l.contentsGravity = .resizeAspect
            l.opacity = 0
            v.layer?.addSublayer(l)
            layers.append(l)
        }
        w.contentView = v
        w.setFrame(screen.frame, display: true)
        w.makeKeyAndOrderFront(nil)
        NSCursor.setHiddenUntilMouseMoves(true)
        // Esc or a click ends the show.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] e in
            if e.type == .leftMouseDown || e.keyCode == 53 { self?.stop(); return nil }
            return e
        }
        window = w
        let t = Thread { [weak self] in self?.run() }
        t.qualityOfService = .userInitiated
        t.start()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        DispatchQueue.main.async {
            if let m = self.monitor { NSEvent.removeMonitor(m) }
            self.window?.orderOut(nil)
            self.window = nil
            self.onEnd?()
        }
    }

    /// Shows `image` with a fade of `duration`; nil fades to black.
    private func show(_ image: CGImage?, fade duration: Double) {
        if let image { Preview.shared.offer(CIImage(cgImage: image), now: true) }
        DispatchQueue.main.async {
            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
            let old = self.layers[self.front]
            if let image {
                self.front ^= 1
                let new = self.layers[self.front]
                CATransaction.setDisableActions(true)
                new.contents = image
                CATransaction.setDisableActions(false)
                new.opacity = 1
            }
            old.opacity = 0
            CATransaction.commit()
        }
    }

    private func sleep(_ s: Double) {
        let end = Date().addingTimeInterval(s)
        while !stopped && Date() < end { Thread.sleep(forTimeInterval: 0.05) }
    }

    /// Lens transitions: every frame is drawn with Core Image into an IOSurface shown by
    /// one layer, at most 4K wide, 50 times a second.
    private func runLens() {
        let scale = screen.backingScaleFactor
        var w = Int(screen.frame.width * scale), h = Int(screen.frame.height * scale)
        if w > 3840 { h = h * 3840 / w; w = 3840 }
        let show = LensShow(library: library, width: w, height: h,
                            period: settings.period, transition: settings.fadeSeconds)
        show.onGroup = { folder in DispatchQueue.main.async { self.onGroup?(folder) } }
        let ctx = Surface.context([.cacheIntermediates: false])
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var pool: CVPixelBufferPool?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        guard let pool else { return }
        let layer = layers[0]
        DispatchQueue.main.sync {
            layer.contentsGravity = .resizeAspect
            layer.opacity = 1
        }
        // Frames stay referenced for a few more frames, so the pool does not draw into a
        // surface that is still on screen.
        var recent: [CVPixelBuffer] = []
        let fps = 50.0, start = Date()
        var n = 0
        while !stopped && !show.exhausted {
            autoreleasepool {
                let img = show.frame(at: Date().timeIntervalSince(start))
                Preview.shared.offer(img)
                // A photo filling the screen: the picture on screen is already this one.
                if show.unchanged && !recent.isEmpty { return }
                var pb: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
                guard let pb else { return }
                ctx.render(img, to: pb,
                           bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: srgb)
                recent.append(pb)
                if recent.count > 4 { recent.removeFirst() }
                guard let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
                DispatchQueue.main.async {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer.contents = surface
                    CATransaction.commit()
                }
            }
            n += 1
            let wait = start.addingTimeInterval(Double(n) / fps).timeIntervalSinceNow
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
        show.stop()
    }

    private func run() {
        if settings.transition == .lens {
            runLens()
            stop()
            return
        }
        let scale = screen.backingScaleFactor
        let w = Int(screen.frame.width * scale), h = Int(screen.frame.height * scale)
        let period = settings.period, fade = settings.fadeSeconds
        var unreadable = 0
        while !stopped, let group = library.nextGroup() {
            DispatchQueue.main.async { self.onGroup?(group.folder) }
            var next = group.photos.first.flatMap { ImageLoader.load($0, fitting: w, h) }
            var shown = 0
            for i in group.photos.indices where !stopped {
                guard let img = next else {
                    next = i + 1 < group.photos.count ? ImageLoader.load(group.photos[i + 1], fitting: w, h) : nil
                    continue
                }
                let started = Date()
                show(img, fade: shown == 0 ? GroupTimeline.blackIn : fade)
                shown += 1
                next = i + 1 < group.photos.count ? ImageLoader.load(group.photos[i + 1], fitting: w, h) : nil
                sleep(period - Date().timeIntervalSince(started))
            }
            if shown == 0 {
                // Whole groups without one readable photo: the folders are gone.
                unreadable += 1
                if unreadable >= 5 { break }
                continue
            }
            unreadable = 0
            show(nil, fade: GroupTimeline.blackOut)
            sleep(GroupTimeline.blackOut + GroupTimeline.blackHold)
        }
        stop()
    }
}
