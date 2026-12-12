// Test driver for the slideshow engine without the UI.
//   cli discover                      list DLNA renderers
//   cli file OUT.ts SECONDS [fhd]     write the stream to a file
//   cli play NAME SECONDS [fhd]       stream to the renderer whose name contains NAME
//   cli hls SECONDS [fhd]             serve live HLS on localhost
//   cli index                         read the metadata of all chosen folders and report
//   cli list                          time the listing of the chosen folders
//   cli serve SECONDS [fhd]           serve the endless stream on localhost, as for a DLNA TV
//   cli stills DIR SECONDS STEP       lens frames as 1920x1080 PNGs every STEP seconds
// Add "lens" to any command to use the lens transitions instead of the crossfade.
import CoreImage
import Foundation
import ImageIO

setbuf(stdout, nil)
let args = CommandLine.arguments
func settings(_ fhd: Bool) -> Settings {
    var s = Settings.load()
    s.quality = fhd ? .fhdH264 : .uhdHEVC
    if args.contains("lens") { s.transition = .lens }
    if let f = ProcessInfo.processInfo.environment["FADE"], let v = Double(f) { s.fade = v }
    LiveClips.shared.use(s.liveFolder)
    return s
}

switch args.count > 1 ? args[1] : "" {
case "stills":
    var s = settings(true)
    s.transition = .lens
    let lib = PhotoLibrary(settings: s)
    lib.scan()
    let show = LensShow(library: lib, width: 1920, height: 1080, period: s.period, transition: s.fadeSeconds)
    show.onGroup = { print("group:", $0) }
    let ctx = Surface.context([:])
    let end = Double(args[3])!, step = Double(args[4])!
    var t = 0.0
    while t <= end + 1e-9 {
        let img = show.frame(at: t)
        let url = URL(fileURLWithPath: args[2]).appendingPathComponent(String(format: "f%07.2f.png", t))
        try! ctx.writePNGRepresentation(of: img, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        t += step
    }
    show.stop()
    print("period", s.period, "transition", s.fadeSeconds)

case "live":   // live PHOTO CLIPDIR OUTDIR: a moving photo over its 4K photo, PNGs at a few times, and the speed
    LiveClips.shared.use(FolderRef(path: args[3], bookmark: nil))
    let url = URL(fileURLWithPath: args[2])
    guard let clip = LiveClips.shared.clip(for: url), let cg = ImageLoader.load(url, fitting: 3840, 2160),
          let full = Surface.photo(cg, width: cg.width, height: cg.height) else { print("no clip or photo"); exit(1) }
    let ctx = Surface.context([.cacheIntermediates: false])
    for s in [0.0, 0.2, 1.0, 2.5, 4.0, 5.5] {
        let img = clip.composite(over: full, photoRect: full.extent, at: s)?.image ?? full
        let out = URL(fileURLWithPath: args[4]).appendingPathComponent(String(format: "live%04.1f.png", s))
        try! ctx.writePNGRepresentation(of: img, to: out, format: .RGBA8, colorSpace: Surface.sRGB)
    }
    // The still photo against the clip's first frame where the mask is full: they should match.
    let clip2 = LiveClips.shared.clip(for: url)!
    let enc = try! VideoEncoder(width: 3840, height: 2160, fps: 50, hevc: true, bitrate: 40_000_000)
    let t0 = Date()
    for f in 0..<250 { autoreleasepool { _ = enc.render(clip2.composite(over: full, photoRect: full.extent, at: Double(f) / 50)?.image ?? full) } }
    print(String(format: "250 frames (5 s) of 4K with the clip in %.2f s", Date().timeIntervalSince(t0)))

case "speed":   // speed SECONDS: 4K lens frames rendered to pixel buffers, no encoding
    var s = settings(false)
    s.transition = .lens
    let lib = PhotoLibrary(settings: s)
    lib.scan()
    let show = LensShow(library: lib, width: 3840, height: 2160, period: s.period, transition: s.fadeSeconds)
    let enc = try! VideoEncoder(width: 3840, height: 2160, fps: 50, hevc: true, bitrate: 40_000_000)
    _ = show.frame(at: 0)
    let t0 = Date()
    let n = Int(Double(args[2])! * 50)
    for f in 0..<n { autoreleasepool { _ = enc.render(show.frame(at: Double(f) / 50)) } }
    print(String(format: "rendered %d frames in %.1f s", n, Date().timeIntervalSince(t0)))
    show.stop()

case "discover":
    for r in SSDP.discover() { print(r.name, "|", r.model, "|", r.host, "|", r.controlURL) }

case "file":
    let s = settings(args.contains("fhd"))
    let lib = PhotoLibrary(settings: s)
    lib.scan()
    print("folders:", lib.folders.count)
    let q = ChunkQueue(maxAhead: 100000)
    let p = StreamProducer(settings: s, library: lib, queue: q, format: .make(s.quality, hls: false))
    p.onGroup = { print("group:", $0) }
    p.onError = { print("error:", $0) }
    p.start()
    let out = FileHandle(forWritingAtPath: args[2]) ?? {
        FileManager.default.createFile(atPath: args[2], contents: nil); return FileHandle(forWritingAtPath: args[2])!
    }()
    let chunks = Int(args[3])!  // one chunk per second of video
    let t0 = Date()
    for i in 0..<chunks {
        guard let d = q.chunk(i) else { break }
        out.write(d)
        q.markRead(i)
    }
    p.stop()
    print(String(format: "wrote %d s of video in %.1f s", chunks, Date().timeIntervalSince(t0)))

case "play":
    let s = settings(args.contains("fhd"))
    guard let r = SSDP.discover().first(where: { $0.name.lowercased().contains(args[2].lowercased()) }) else {
        print("renderer not found"); exit(1)
    }
    let lib = PhotoLibrary(settings: s)
    lib.scan()
    let q = ChunkQueue()
    let srv = StreamServer(queue: q)
    srv.onLog = { print($0) }
    try! srv.start()
    let p = StreamProducer(settings: s, library: lib, queue: q, format: .make(s.quality, hls: false))
    p.onGroup = { print("group:", $0) }
    p.start()
    while q.writeIndex < 4 { Thread.sleep(forTimeInterval: 0.3) }
    let url = URL(string: "http://\(localAddress(toward: r.host)!):\(srv.port)/fotos.ts")!
    let c = DLNAController(renderer: r)
    c.onLog = { print($0) }
    print("play", url, c.play(url, title: "Test"))
    c.startWatchdog(title: "Test")
    let end = Date().addingTimeInterval(Double(args[3])!)
    while Date() < end {
        Thread.sleep(forTimeInterval: 10)
        print("state", c.state() ?? "no answer", "read", q.readIndex, "written", q.writeIndex)
    }

case "index":
    let t0 = Date()
    let s = Settings.load()
    PhotoIndex.shared.run(s)
    let snap = PhotoIndex.shared.snapshot
    let f = PhotoFacets(files: snap.files, entries: snap.entries, filter: s.filter)
    print(String(format: "%d photos in %.0f s, %d without a date, %d tags, %d labels", f.indexed, Date().timeIntervalSince(t0),
                 f.withoutDate, f.tags.count, f.labels.count))

case "list":
    let t0 = Date()
    let (folders, stamps) = PhotoLibrary.listWithStamps(Settings.load())
    print(String(format: "%d folders, %d photos, %d with size and time, %.1f s", folders.count,
                 folders.values.reduce(0) { $0 + $1.count }, stamps.count, Date().timeIntervalSince(t0)))
    // The listing must give the same size and time as asking about each file.
    var differ = 0
    for (path, stamp) in stamps {
        var st = stat()
        if stat(path, &st) != 0 || Double(st.st_mtimespec.tv_sec) != stamp.mtime || Int64(st.st_size) != stamp.size { differ += 1 }
    }
    print("stamps that differ from stat:", differ)

case "serve":
    let s = settings(args.contains("fhd"))
    let lib = PhotoLibrary(settings: s)
    lib.scan()
    let q = ChunkQueue()
    let srv = StreamServer(queue: q)
    srv.onLog = { print($0) }
    try! srv.start()
    let p = StreamProducer(settings: s, library: lib, queue: q, format: .make(s.quality, hls: false))
    p.onGroup = { print("group:", $0) }
    p.onError = { print("error:", $0) }
    p.start()
    print("http://127.0.0.1:\(srv.port)/fotos.ts")
    Thread.sleep(forTimeInterval: Double(args[2])!)
    print("read", q.readIndex, "written", q.writeIndex)

case "hls":
    let s = settings(args.contains("fhd"))
    let lib = PhotoLibrary(settings: s)
    lib.scan()
    let q = ChunkQueue(maxAhead: 30, keep: 12)
    let srv = StreamServer(queue: q, hls: true)
    try! srv.start()
    let p = StreamProducer(settings: s, library: lib, queue: q, format: .make(s.quality, hls: true))
    p.start()
    print("http://127.0.0.1:\(srv.port)/live.m3u8")
    Thread.sleep(forTimeInterval: Double(args[2])!)

default:
    print("usage: cli discover | file OUT.ts CHUNKS [fhd] | play NAME SECONDS [fhd] | serve SECONDS [fhd] | hls SECONDS [fhd] | index | list")
}
