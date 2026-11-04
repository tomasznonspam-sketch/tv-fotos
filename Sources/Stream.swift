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
    private(set) var writeIndex = 0
    /// The chunk a reader resumes from after reconnecting.
    private(set) var readIndex = 0
    private var closed = false
    let maxAhead: Int
    /// How many already-read chunks stay available (HLS players fetch a few behind the edge).
    let keep: Int

    init(maxAhead: Int = 40, keep: Int = 3) { self.maxAhead = maxAhead; self.keep = keep }

    func append(_ d: Data, startsChunk: Bool, pts: Int64) {
        cond.lock()
        if startsChunk && !pending.isEmpty {
            chunks[writeIndex] = pending
            starts[writeIndex] = pendingStart
            writeIndex += 1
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
        while !closed && writeIndex - readIndex > maxAhead { cond.wait() }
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
        readIndex = i + 1
        for k in chunks.keys where k < i - keep { chunks[k] = nil; starts[k] = nil }
        cond.broadcast()
        cond.unlock()
    }

    func close() {
        cond.lock(); closed = true; cond.broadcast(); cond.unlock()
    }
}

/// A photo being decoded in the background; get() waits for it.
final class PendingImage {
    private var image: CIImage?
    private let ready = DispatchSemaphore(value: 0)
    func set(_ i: CIImage) { image = i; ready.signal() }
    func get() -> CIImage {
        ready.wait(); ready.signal()
        return image!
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
    private let loadQueue = DispatchQueue(label: "photo-loader", qos: .utility)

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
        let black = canvasImage(nil, width, height)
        while !stopped, let group = library.nextGroup() {
            onGroup?(group.folder)
            // Photos load one at a time on a serial queue while the previous one is encoded,
            // so at most two decoded photos are in memory.
            var pending: [Int: PendingImage] = [:]
            func ensure(_ i: Int) {
                guard i < group.photos.count, pending[i] == nil else { return }
                let p = PendingImage()
                let url = group.photos[i]
                loadQueue.async { [width, height] in
                    p.set(canvasImage(ImageLoader.load(url, fitting: width, height), width, height))
                }
                pending[i] = p
            }
            func image(_ i: Int) -> CIImage { i < 0 ? black : pending[i]!.get() }
            let timeline = GroupTimeline(count: group.photos.count, fps: fps,
                                         period: settings.period, fade: settings.fadeSeconds)
            for k in 0..<group.photos.count where !stopped {
                pending = pending.filter { $0.key >= k }   // forget photos already shown
                ensure(k)
                ensure(k + 1)
                var still: (Int, CVPixelBuffer)?
                for f in timeline.frames(for: k) {
                    if stopped || !queue.waitForRoom() { break }
                    // A bare Thread has no autorelease pool: drain CoreImage/VideoToolbox objects each frame.
                    autoreleasepool {
                        switch f {
                        case .hold(let i):
                            if still?.0 != i, let pb = encoder.render(image(i)) { still = (i, pb) }
                            if let pb = still?.1 { encoder.encode(pb) }
                        case .blend(let a, let b, let t):
                            if let pb = encoder.render(dissolve(image(a), image(b), t)) { encoder.encode(pb) }
                        }
                    }
                }
            }
        }
        if !stopped && library.folders.isEmpty { onError?(L("error.nophotos")) }
        encoder.finish()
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
