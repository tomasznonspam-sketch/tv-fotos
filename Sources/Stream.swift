// The endless slideshow stream: frames -> encoder -> MPEG-TS chunks -> HTTP to the TV,
// either as one continuous stream (DLNA) or as live HLS segments (AirPlay, Chromecast).
import CoreImage
import Foundation
import Network

/// Encoded stream split into chunks at keyframes (about one second each).
/// The producer blocks while too much is buffered ahead of what the TV has read.
final class ChunkQueue {
    private let cond = NSCondition()
    private var chunks: [Int: Data] = [:]
    private var starts: [Int: Int64] = [:]   // first PTS of each chunk (90 kHz)
    private var pending = Data()
    private var pendingStart: Int64 = 0
    private var written = 0
    private var read = 0
    /// How many chunks have been produced.
    var writeIndex: Int { cond.lock(); defer { cond.unlock() }; return written }
    /// The chunk a reader resumes from after reconnecting.
    var readIndex: Int { cond.lock(); defer { cond.unlock() }; return read }
    private var closed = false
    let maxAhead: Int
    /// How many already-read chunks stay available (HLS players fetch a few behind the edge).
    let keep: Int

    init(maxAhead: Int = 40, keep: Int = 3) { self.maxAhead = maxAhead; self.keep = keep }

    func append(_ d: Data, startsChunk: Bool, pts: Int64) {
        cond.lock()
        if startsChunk && !pending.isEmpty {
            chunks[written] = pending
            starts[written] = pendingStart
            written += 1
            pending = Data()
            cond.broadcast()
        }
        if pending.isEmpty { pendingStart = pts }
        pending.append(d)
        cond.unlock()
    }

    /// Start time of a chunk in seconds, waiting for the chunk if needed.
    func startTime(_ i: Int) -> Double? {
        guard chunk(i) != nil else { return nil }
        cond.lock(); defer { cond.unlock() }
        return starts[i].map { Double($0) / 90000 }
    }

    /// A chunk that is still kept, without waiting.
    func peek(_ i: Int) -> Data? {
        cond.lock(); defer { cond.unlock() }
        return chunks[i]
    }

    /// Blocks the producer while the reader is far behind.
    func waitForRoom() -> Bool {
        cond.lock(); defer { cond.unlock() }
        while !closed && written - read > maxAhead { cond.wait() }
        return !closed
    }

    /// Next chunk for a reader, waiting for it to be produced.
    func chunk(_ i: Int) -> Data? {
        cond.lock(); defer { cond.unlock() }
        while !closed && chunks[i] == nil { cond.wait() }
        return closed ? nil : chunks[i]
    }

    func markRead(_ i: Int) {
        cond.lock()
        read = i + 1
        for k in chunks.keys where k < i - keep { chunks[k] = nil; starts[k] = nil }
        cond.broadcast()
        cond.unlock()
    }

    func close() {
        cond.lock(); closed = true; cond.broadcast(); cond.unlock()
    }
}

struct StreamFormat {
    let hevc: Bool
    let width: Int, height: Int
    let bitrate: Int

    /// DLNA TVs get HEVC in 4K; HLS (AirPlay, Chromecast) needs H.264 in MPEG-TS.
    static func make(_ quality: Quality, hls: Bool) -> StreamFormat {
        switch (quality, hls) {
        case (.uhdHEVC, false): return StreamFormat(hevc: true, width: 3840, height: 2160, bitrate: 30_000_000)
        // HLS in TS carries only H.264, and Apple TV won't play 4K50 H.264: AirPlay/Cast get 1080p.
        case (.uhdHEVC, true): return StreamFormat(hevc: false, width: 1920, height: 1080, bitrate: 16_000_000)
        case (.fhdH264, _): return StreamFormat(hevc: false, width: 1920, height: 1080, bitrate: 16_000_000)
        }
    }
}

/// Produces the slideshow as an encoded stream into a ChunkQueue on its own thread.
final class StreamProducer {
    let settings: Settings
    let library: PhotoLibrary
    let queue: ChunkQueue
    let width: Int, height: Int, fps = 50
    let hevc: Bool
    let bitrate: Int
    var onGroup: ((String) -> Void)?
    var onError: ((String) -> Void)?
    private var stopped = false

    init(settings: Settings, library: PhotoLibrary, queue: ChunkQueue, format: StreamFormat) {
        self.settings = settings
        self.library = library
        self.queue = queue
        hevc = format.hevc
        width = format.width
        height = format.height
        bitrate = format.bitrate
    }

    func start() {
        let t = Thread { [weak self] in self?.run() }
        t.qualityOfService = .utility
        t.start()
    }

    func stop() { stopped = true; queue.close() }

    private func run() {
        let encoder: VideoEncoder
        do {
            encoder = try VideoEncoder(width: width, height: height, fps: fps, hevc: hevc, bitrate: bitrate)
        } catch {
            onError?(L("error.encoder")); return
        }
        let mux = TSMuxer(hevc: hevc)
        encoder.onFrame = { [queue] au, pts, key in
            queue.append(mux.mux(au, pts: pts, key: key), startsChunk: key, pts: pts)
        }
        if settings.transition == .lens {
            runLens(encoder)
        } else {
            runGroups(encoder)
        }
        encoder.finish()
        // Only a stop ends a show; getting here without one means the photos ran out or
        // can no longer be read (a network folder that went away).
        if !stopped { onError?(L("error.nophotos")) }
    }

    private func runLens(_ encoder: VideoEncoder) {
        let show = LensShow(library: library, width: width, height: height,
                            period: settings.period, transition: settings.fadeSeconds)
        show.onGroup = onGroup
        var n = 0
        var still: CVPixelBuffer?
        while !stopped && !show.exhausted && queue.waitForRoom() {
            // A bare Thread has no autorelease pool: drain CoreImage/VideoToolbox objects each frame.
            autoreleasepool {
                let img = show.frame(at: Double(n) / Double(fps))
                Preview.shared.offer(img)
                // While a photo fills the screen nothing moves: the frame is drawn once
                // and encoded again, as in a crossfade show.
                if !show.unchanged || still == nil { still = encoder.render(img) }
                if let still { encoder.encode(still) }
            }
            n += 1
        }
        show.stop()
    }

    /// A photo of a crossfade show: on its canvas, with its moving-photo clip if it has one.
    private struct Shown {
        let image: CIImage
        let clip: LiveClip?
        let rect: CGRect
    }

    private func runGroups(_ encoder: VideoEncoder) {
        let black = canvasImage(nil, width, height)
        let timeline = GroupTimeline(fps: fps, period: settings.period, fade: settings.fadeSeconds)
        var unreadable = 0
        while !stopped, let group = library.nextGroup() {
            // Photos are decoded one ahead, so two are in memory. A file that cannot be
            // read is left out instead of showing black for its turn.
            var urls = group.photos[...]
            func nextPhoto() -> Shown? {
                while !stopped, let url = urls.popFirst() {
                    let cg = autoreleasepool { ImageLoader.load(url, fitting: width, height) }
                    if let cg {
                        // Where the photo sits on the canvas (centred), in Core Image coordinates.
                        let x = ((Double(width) - Double(cg.width)) / 2).rounded()
                        let top = ((Double(height) - Double(cg.height)) / 2).rounded()
                        let rect = CGRect(x: x, y: Double(height) - top - Double(cg.height),
                                          width: Double(cg.width), height: Double(cg.height))
                        return Shown(image: canvasImage(cg, width, height), clip: LiveClips.shared.clip(for: url), rect: rect)
                    }
                    appLog("cannot read \(url.lastPathComponent)")
                }
                return nil
            }
            guard var current = nextPhoto() else {
                // Whole groups without one readable photo: the folders are gone.
                unreadable += 1
                if unreadable >= 5 { return }
                continue
            }
            unreadable = 0
            onGroup?(group.folder)
            var first = true
            while !stopped {
                let next = nextPhoto()
                current.clip?.prepare()
                let frames = timeline.frames(first: first, last: next == nil)
                // A moving photo comes alive during the hold and ends just before the move on.
                let lead = frames.prefix { if case .blend(.black, .current, _) = $0 { return true }; return false }.count
                let holds = frames.filter { if case .hold(.current) = $0 { return true }; return false }.count
                let start = current.clip?.start(hold: Double(holds) / Double(fps)) ?? 0
                var still: (GroupTimeline.Slot, Int, CVPixelBuffer)?
                for (fi, f) in frames.enumerated() {
                    if stopped || !queue.waitForRoom() { break }
                    autoreleasepool {
                        var shown = current.image, key = -1
                        if fi >= lead, let clip = current.clip,
                           let c = clip.composite(over: current.image, photoRect: current.rect,
                                                  at: Double(fi - lead) / Double(fps) - start) {
                            (shown, key) = (c.image, c.key)
                        }
                        func image(_ slot: GroupTimeline.Slot) -> CIImage {
                            switch slot {
                            case .current: return shown
                            case .next: return next?.image ?? black
                            case .black: return black
                            }
                        }
                        switch f {
                        case .hold(let slot):
                            let k = slot == .current ? key : -1
                            Preview.shared.offer(image(slot))
                            if still?.0 != slot || still?.1 != k, let pb = encoder.render(image(slot)) { still = (slot, k, pb) }
                            if let pb = still?.2 { encoder.encode(pb) }
                        case .blend(let a, let b, let t):
                            let img = dissolve(image(a), image(b), t)
                            Preview.shared.offer(img)
                            if let pb = encoder.render(img) { encoder.encode(pb) }
                        }
                    }
                }
                guard let next else { break }
                current = next
                first = false
            }
        }
    }
}

/// HTTP server for the stream.
///   /fotos.ts       one endless MPEG-TS stream (DLNA TVs)
///   /live.m3u8      live HLS playlist, segments /seg/N.ts (AirPlay, Chromecast)
final class StreamServer {
    private var listener: NWListener?
    private let queue: ChunkQueue
    private let ioQueue = DispatchQueue(label: "stream-server")
    private var current: NWConnection?
    private let hls: Bool
    private let stateLock = NSLock()
    private var published = -1          // newest HLS segment in the playlist
    private var durations: [Int: Double] = [:]
    private var running = true
    var onLog: ((String) -> Void)?
    private(set) var port: UInt16 = 0

    init(queue: ChunkQueue, hls: Bool = false) {
        self.queue = queue
        self.hls = hls
    }

    func start() throws {
        let l = try NWListener(using: .tcp, on: .any)
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { st in if case .ready = st { ready.signal() } }
        l.start(queue: ioQueue)
        _ = ready.wait(timeout: .now() + 5)
        port = l.port?.rawValue ?? 0
        guard port != 0 else {
            l.cancel()
            throw NSError(domain: "StreamServer", code: 1)
        }
        listener = l
        if hls {
            let t = Thread { [weak self] in self?.publishLoop() }
            t.start()
        }
    }

    func stop() {
        running = false
        listener?.cancel()
        current?.cancel()
    }

    /// Adds segments to the live playlist in real time. The producer may run ahead, but a
    /// live HLS player expects the playlist edge to advance at playback speed.
    private func publishLoop() {
        let preroll = 3
        var t0: Date?
        var first = 0.0
        var i = 0
        while running {
            guard let start = queue.startTime(i), let next = queue.startTime(i + 1) else { return }
            if t0 == nil { first = start; t0 = Date() }
            if i >= preroll {
                let due = t0!.addingTimeInterval(start - first - Double(preroll))
                let wait = due.timeIntervalSinceNow
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            stateLock.lock()
            durations[i] = next - start
            durations[i - 30] = nil
            published = i
            stateLock.unlock()
            queue.markRead(i)
            i += 1
        }
    }

    private func playlist() -> String {
        stateLock.lock(); defer { stateLock.unlock() }
        // Long enough that AVPlayer/Apple TV buffer before the window slides past them.
        let window = 20
        let firstSeg = max(0, published - window + 1)
        var target = 1.0
        for k in firstSeg...max(firstSeg, published) { target = max(target, durations[k] ?? 1) }
        var s = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(Int(target.rounded(.up)))\n" +
                "#EXT-X-MEDIA-SEQUENCE:\(firstSeg)\n"
        if published >= 0 {
            for k in firstSeg...published {
                s += String(format: "#EXTINF:%.3f,\n", durations[k] ?? 1) + "seg/\(k).ts\n"
            }
        }
        return s
    }

    private func respond(_ c: NWConnection, status: String, type: String, body: Data?, head: Bool) {
        var h = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nAccess-Control-Allow-Origin: *\r\n" +
                "Cache-Control: no-cache\r\nConnection: close\r\n"
        if let body { h += "Content-Length: \(body.count)\r\n" }
        var out = (h + "\r\n").data(using: .utf8)!
        if !head, let body { out.append(body) }
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: ioQueue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else { c.cancel(); return }
            let parts = req.split(separator: " ", maxSplits: 2)
            let head = parts.first == "HEAD"
            let path = parts.count > 1 ? String(parts[1]) : "/"
            if path.hasPrefix("/live.m3u8") {
                self.respond(c, status: "200 OK", type: "application/vnd.apple.mpegurl",
                             body: self.playlist().data(using: .utf8), head: head)
            } else if path.hasPrefix("/seg/"), let n = Int(path.dropFirst(5).replacingOccurrences(of: ".ts", with: "")) {
                if let d = self.queue.peek(n) {
                    self.respond(c, status: "200 OK", type: "video/mp2t", body: d, head: head)
                } else {
                    self.respond(c, status: "404 Not Found", type: "text/plain", body: Data(), head: head)
                }
            } else {
                self.continuous(c, head: head)
            }
        }
    }

    private func continuous(_ c: NWConnection, head: Bool) {
        let h = """
        HTTP/1.0 200 OK\r
        Content-Type: video/mpeg\r
        transferMode.dlna.org: Streaming\r
        contentFeatures.dlna.org: DLNA.ORG_OP=00;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000\r
        Connection: close\r
        \r

        """
        if head {
            c.send(content: h.data(using: .utf8), completion: .contentProcessed { _ in c.cancel() })
            return
        }
        // One live reader: a new request (the TV reconnects now and then) replaces the old one
        // and resumes at the chunk the old one was sending.
        current?.cancel()
        current = c
        onLog?("TV connected, resuming at chunk \(queue.readIndex)")
        c.send(content: h.data(using: .utf8), completion: .contentProcessed { _ in })
        sendChunk(queue.readIndex, on: c)
    }

    private func sendChunk(_ i: Int, on c: NWConnection) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, let data = self.queue.chunk(i) else { c.cancel(); return }
            c.send(content: data, completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                if err != nil || self.current !== c { c.cancel(); return }
                self.queue.markRead(i)
                self.sendChunk(i + 1, on: c)
            })
        }
    }
}
