// Playing the HLS stream with AVPlayer and sending it over AirPlay. macOS has no public API
// to pick an AirPlay receiver in code, so the window shows the system AirPlay button.
import AppKit
import AVFoundation
import AVKit

final class AirPlayShow: NSObject {
    let url: URL
    let target: String
    var onEnd: (() -> Void)?
    private var window: NSWindow?
    private let player: AVPlayer
    private var observation: NSKeyValueObservation?
    private var closeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var keeper: Timer?

    init(url: URL, target: String) {
        self.url = url
        self.target = target
        player = AVPlayer(url: url)
        player.allowsExternalPlayback = true
        player.automaticallyWaitsToMinimizeStalling = false
    }

    func start() {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .minimal
        let picker = AVRoutePickerView()
        picker.player = player
        picker.isRoutePickerButtonBordered = false
        let label = NSTextField(wrappingLabelWithString: L("airplay.hint", target))
        label.font = .systemFont(ofSize: 13)
        let bar = NSStackView(views: [picker, label])
        bar.orientation = .horizontal
        bar.spacing = 10
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        let stack = NSStackView(views: [view, bar])
        stack.orientation = .vertical
        stack.spacing = 0
        picker.widthAnchor.constraint(equalToConstant: 32).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 32).isActive = true
        view.heightAnchor.constraint(greaterThanOrEqualToConstant: 270).isActive = true

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = L("airplay.title")
        w.contentView = stack
        w.center()
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        window = w
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w,
                                                               queue: .main) { [weak self] _ in self?.finish() }
        observation = player.observe(\.isExternalPlaybackActive, options: [.new]) { p, _ in
            appLog("AirPlay external playback active: \(p.isExternalPlaybackActive)")
        }
        statusObservation = player.currentItem?.observe(\.status, options: [.new]) { item, _ in
            appLog("AirPlay item status: \(item.status.rawValue) \(item.error?.localizedDescription ?? "")")
        }
        player.play()
        // A live stream must not stall behind the sliding playlist: if the playhead is not
        // inside buffered data, jump to the newest buffered range and keep playing.
        keeper = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.player.currentItem == nil || self.player.currentItem?.status == .failed {
                appLog("AirPlay: reloading stream (\(self.player.currentItem?.error?.localizedDescription ?? "no item"))")
                self.player.replaceCurrentItem(with: AVPlayerItem(url: self.url))
                self.player.play()
                return
            }
            guard let item = self.player.currentItem, item.status == .readyToPlay else { return }
            let now = item.currentTime()
            let ranges = item.loadedTimeRanges.map { $0.timeRangeValue }
            if let last = ranges.last, !ranges.contains(where: { $0.containsTime(now) }) {
                appLog("AirPlay: catching up \(now.seconds) -> \(last.start.seconds)")
                self.player.seek(to: last.start, toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
            }
            if self.player.timeControlStatus != .playing { self.player.play() }
        }
    }

    private func finish() {
        keeper?.invalidate()
        keeper = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let o = closeObserver { NotificationCenter.default.removeObserver(o) }
        closeObserver = nil
        window = nil
        onEnd?()
    }

    func stop() {
        if let w = window { w.close() } else { finish() }
    }
}
