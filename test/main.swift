// Test driver for the slideshow engine without the UI.
//   cli discover                      list DLNA renderers
//   cli file OUT.ts SECONDS [fhd]     write the stream to a file
//   cli play NAME SECONDS [fhd]       stream to the renderer whose name contains NAME
//   cli hls SECONDS [fhd]             serve live HLS on localhost
//   cli index                         read the metadata of all chosen folders and report
import Foundation

setbuf(stdout, nil)
let args = CommandLine.arguments
func settings(_ fhd: Bool) -> Settings {
    var s = Settings.load()
    s.quality = fhd ? .fhdH264 : .uhdHEVC
    return s
}

switch args.count > 1 ? args[1] : "" {
case "discover":
    for r in SSDP.discover() { print(r.name, "|", r.model, "|", r.host, "|", r.controlURL) }

case "file":
    let s = settings(args.count > 4)
    let lib = PhotoLibrary(settings: s)
    lib.scan()
    print("folders:", lib.folders.count)
    let q = ChunkQueue(maxAhead: 100000)
    let p = StreamProducer(settings: s, library: lib, queue: q, format: .make(s.quality, hls: false))
    p.onGroup = { print("group:", $0) }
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
    let s = settings(args.count > 4)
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
        print("state", c.state(), "read", q.readIndex, "written", q.writeIndex)
    }

case "index":
    let t0 = Date()
    let s = Settings.load()
    PhotoIndex.shared.run(s)
    let snap = PhotoIndex.shared.snapshot
    let f = PhotoFacets(files: snap.files, entries: snap.entries, filter: s.filter)
    print(String(format: "%d photos in %.0f s, %d without a date, %d tags, %d labels", f.indexed, Date().timeIntervalSince(t0),
                 f.withoutDate, f.tags.count, f.labels.count))

case "hls":
    let s = settings(args.count > 3)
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
    print("usage: cli discover | file OUT.ts CHUNKS [fhd] | play NAME SECONDS [fhd] | hls SECONDS [fhd] | index")
}
