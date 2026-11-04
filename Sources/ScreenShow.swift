// Slideshow on one of the Mac's own displays (built-in, monitor or projector).
import AppKit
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

    private func run() {
        let scale = screen.backingScaleFactor
        let w = Int(screen.frame.width * scale), h = Int(screen.frame.height * scale)
        let period = settings.period, fade = settings.fadeSeconds
        while !stopped, let group = library.nextGroup() {
            DispatchQueue.main.async { self.onGroup?(group.folder) }
            var next = group.photos.first.flatMap { ImageLoader.load($0, fitting: w, h) }
            for i in group.photos.indices where !stopped {
                guard let img = next else {
                    next = i + 1 < group.photos.count ? ImageLoader.load(group.photos[i + 1], fitting: w, h) : nil
                    continue
                }
                let started = Date()
                show(img, fade: i == 0 ? GroupTimeline.blackIn : fade)
                next = i + 1 < group.photos.count ? ImageLoader.load(group.photos[i + 1], fitting: w, h) : nil
                sleep(period - Date().timeIntervalSince(started))
            }
            show(nil, fade: GroupTimeline.blackOut)
            sleep(GroupTimeline.blackOut + GroupTimeline.blackHold)
        }
        stop()
    }
}
