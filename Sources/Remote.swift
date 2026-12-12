// Control from an iPad or phone: a small web page on the local network that shows what the
// show is doing, with a preview, and starts and stops it.
import CoreImage
import Foundation
import ImageIO
import Network
import SystemConfiguration
import dnssd

/// The latest frame of the show, as a small JPEG for the control page. Frames are only
/// turned into JPEGs while a page is asking for them.
final class Preview {
    static let shared = Preview()
    /// A page is taken to be open this long after it last asked (it asks every 3 s).
    static let watching = 10.0
    private let lock = NSLock()
    private var jpeg: Data?
    private var last = Date.distantPast
    private var asked = Date.distantPast
    private var busy = false
    /// A photo that stays on screen and was not made into a JPEG, for a page opened later.
    private var still: CIImage?
    private let ctx = Surface.context([.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "dk.fo-to.tvfotos.preview", qos: .utility)

    /// Called by the renderers with each frame; keeps one every 2 seconds, or this one
    /// if `now` (a photo that stays on screen). Cheap when it does not keep the frame.
    func offer(_ image: CIImage, now: Bool = false) {
        lock.lock()
        if now { still = image }
        guard Date().timeIntervalSince(asked) < Self.watching else {
            jpeg = nil      // nobody is looking: the kept picture is no longer the latest
            lock.unlock()
            return
        }
        guard !busy, now || Date().timeIntervalSince(last) >= 2 else { lock.unlock(); return }
        still = nil
        encode(image)
        lock.unlock()
    }

    /// Call with the lock held.
    private func encode(_ image: CIImage) {
        busy = true
        last = Date()
        let scale = 960 / max(1, image.extent.width)
        let small = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale])
        queue.async { [self] in
            let d = ctx.jpegRepresentation(of: small, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                           options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.7])
            lock.lock(); jpeg = d; busy = false; lock.unlock()
        }
    }

    func clear() { lock.lock(); jpeg = nil; still = nil; lock.unlock() }

    /// The latest JPEG, for the page. Asking also keeps the previews coming; the first
    /// answer after a pause is nil, and the page asks again.
    var latest: Data? {
        lock.lock(); defer { lock.unlock() }
        asked = Date()
        if let s = still, !busy {
            still = nil
            encode(s)
        }
        return jpeg
    }
}

/// Announces a name such as tvfotos.local for this Mac on the local network (Bonjour), so
/// the control page has an address that is easy to type. Follows the Mac's IP address.
final class LocalName {
    let name: String
    private var conn: DNSServiceRef?
    private var record: DNSRecordRef?
    private var ip: String?
    private var timer: DispatchSourceTimer?
    private(set) var ok = false

    init(_ name: String) { self.name = name }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: 30)
        t.setEventHandler { [weak self] in self?.refresh() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if let conn { DNSServiceRefDeallocate(conn) }
        conn = nil; record = nil; ip = nil; ok = false
    }

    private func refresh() {
        let now = localAddress(toward: "8.8.8.8")
        guard now != ip else { return }
        if let conn { DNSServiceRefDeallocate(conn) }
        conn = nil; record = nil; ok = false
        ip = now
        guard let now else { return }
        var addr = in_addr()
        guard inet_pton(AF_INET, now, &addr) == 1, DNSServiceCreateConnection(&conn) == kDNSServiceErr_NoError else { return }
        let err = withUnsafeBytes(of: &addr) { p in
            DNSServiceRegisterRecord(conn, &record, DNSServiceFlags(kDNSServiceFlagsUnique), 0, "\(name).local.",
                                     UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN), 4, p.baseAddress, 120,
                                     { _, _, _, code, _ in
                                         if code != kDNSServiceErr_NoError { appLog("remote: name not announced, error \(code)") }
                                     }, nil)
        }
        if err == kDNSServiceErr_NoError {
            DNSServiceSetDispatchQueue(conn, .main)
            ok = true
            appLog("remote: announced \(name).local at \(now)")
        } else {
            appLog("remote: name not announced, error \(err)")
        }
    }
}

/// The web server for the control page. It takes the usual web port, so the address needs
/// no number, or a fixed spare port if another program has it.
///   GET  /             the page
///   GET  /state        what the app is doing, as JSON
///   GET  /preview.jpg  the latest frame
///   POST /start, /stop, /discover, /settings   (need the header X-TV-Fotos: 1)
final class RemoteServer {
    static let ports: [UInt16] = [80, 8090]
    static let name = "tvfotos"
    private(set) var port: UInt16 = 0
    private let localName = LocalName(RemoteServer.name)
    /// Read and act on the main thread.
    var state: (() -> [String: Any])?
    var act: ((String, [String: Any]) -> Void)?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "dk.fo-to.tvfotos.remote")

    var running: Bool { listener != nil }

    /// Addresses to open on the iPad: tvfotos.local, the Mac's own Bonjour name, and its
    /// IP address.
    var addresses: [String] {
        let suffix = port == 80 ? "" : ":\(port)"
        var out = ["http://\(Self.name).local\(suffix)"]
        if let name = SCDynamicStoreCopyLocalHostName(nil) as String? { out.append("http://\(name).local\(suffix)") }
        if let ip = localAddress(toward: "8.8.8.8") { out.append("http://\(ip)\(suffix)") }
        return out
    }

    func start() -> Bool {
        guard listener == nil else { return true }
        for p in Self.ports {
            if let l = listen(on: p) {
                listener = l
                port = p
                localName.start()
                return true
            }
        }
        return false
    }

    private func listen(on number: UInt16) -> NWListener? {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: number),
              let l = try? NWListener(using: params, on: port) else { return nil }
        let ready = DispatchSemaphore(value: 0)
        var ok = false
        l.stateUpdateHandler = { st in
            switch st {
            case .ready: ok = true; ready.signal()
            case .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        guard ok else { l.cancel(); return nil }
        return l
    }

    func stop() {
        listener?.cancel()
        listener = nil
        localName.stop()
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ received: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self, err == nil else { c.cancel(); return }
            var buf = received
            if let data { buf.append(data) }
            guard buf.count < 1_000_000 else { c.cancel(); return }
            guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if done { c.cancel() } else { self.read(c, buf) }
                return
            }
            let lines = String(decoding: buf[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            guard first.count >= 2 else { c.cancel(); return }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let i = line.firstIndex(of: ":") else { continue }
                headers[line[..<i].lowercased()] = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
            let length = Int(headers["content-length"] ?? "") ?? 0
            let body = buf[end.upperBound...]
            if body.count < length {
                if done { c.cancel() } else { self.read(c, buf) }
                return
            }
            self.handle(c, method: String(first[0]), target: String(first[1]), headers: headers,
                        body: Data(body.prefix(length)))
        }
    }

    private func handle(_ c: NWConnection, method: String, target: String, headers: [String: String], body: Data) {
        let path = target.split(separator: "?").first.map(String.init) ?? "/"
        switch (method, path) {
        case ("GET", "/"), ("GET", "/index.html"):
            send(c, "200 OK", "text/html; charset=utf-8", Data(Self.page.utf8))
        case ("GET", "/state"):
            sendState(c)
        case ("GET", "/browse"):
            let query = target.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            let path = URLComponents(string: "?" + query)?.queryItems?.first { $0.name == "path" }?.value ?? ""
            let d = (try? JSONSerialization.data(withJSONObject: Self.browse(path))) ?? Data("{}".utf8)
            send(c, "200 OK", "application/json", d)
        case ("GET", "/preview.jpg"):
            if let d = Preview.shared.latest { send(c, "200 OK", "image/jpeg", d) }
            else { send(c, "404 Not Found", "text/plain", Data()) }
        case ("POST", _):
            // A page from another site cannot send this header without asking first, which
            // this server never allows, so only the control page can act.
            guard headers["x-tv-fotos"] == "1" else { send(c, "403 Forbidden", "text/plain", Data()); return }
            let args = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let action = String(path.dropFirst())
            DispatchQueue.main.sync { act?(action, args) }
            sendState(c)
        default:
            send(c, "404 Not Found", "text/plain", Data())
        }
    }

    private func sendState(_ c: NWConnection) {
        let s = DispatchQueue.main.sync { state?() ?? [:] }
        let d = (try? JSONSerialization.data(withJSONObject: s)) ?? Data("{}".utf8)
        send(c, "200 OK", "application/json", d)
    }

    private func send(_ c: NWConnection, _ status: String, _ type: String, _ body: Data) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n" +
                   "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    // MARK: choosing folders

    /// Where folders can be chosen from the page: mounted disks and network shares (the
    /// NAS), and the Pictures folder. The startup disk is left out.
    static func browseRoots() -> [URL] {
        let fm = FileManager.default
        var out: [URL] = []
        let volumes = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: "/Volumes"), includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles])) ?? []
        for v in volumes.sorted(by: { naturalLess($0.lastPathComponent, $1.lastPathComponent) })
        where v.resolvingSymlinksInPath().path != "/" {
            out.append(v)
        }
        out.append(fm.homeDirectoryForCurrentUser.appendingPathComponent("Pictures"))
        return out
    }

    /// True if `path` is an existing folder inside one of the roots.
    static func allowed(_ path: String) -> Bool {
        let real = URL(fileURLWithPath: path).standardized.resolvingSymlinksInPath().path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isDir), isDir.boolValue else { return false }
        return browseRoots().contains { root in
            let r = root.resolvingSymlinksInPath().path
            return real == r || real.hasPrefix(r + "/")
        }
    }

    /// The subfolders of `path`, or the roots for an empty path.
    static func browse(_ path: String) -> [String: Any] {
        if path.isEmpty || !allowed(path) {
            return ["path": "", "parent": NSNull(), "dirs": browseRoots().map { ["name": $0.lastPathComponent, "path": $0.path] }]
        }
        let url = URL(fileURLWithPath: path).standardized
        let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        // "#recycle" and "@eaDir" are the NAS's own bin and thumbnails (Synology).
        let dirs = items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .filter { !$0.lastPathComponent.hasPrefix("#") && !$0.lastPathComponent.hasPrefix("@") }
            .map(\.lastPathComponent).sorted(by: naturalLess)
            .map { ["name": $0, "path": url.appendingPathComponent($0).path] }
        let isRoot = browseRoots().contains { $0.standardized.path == url.path }
        let parent: Any = isRoot ? "" : url.deletingLastPathComponent().path
        return ["path": url.path, "parent": parent, "dirs": dirs]
    }

    // MARK: the page

    private static let texts: [String: String] = {
        var t: [String: String] = [:]
        for (k, key) in [("lang", "lang"), ("start", "button.start"), ("restart", "button.restart"),
                         ("stop", "button.stop"), ("dirty", "status.dirty"), ("device", "section.device"),
                         ("none", "device.none"), ("search", "device.search"), ("searching", "device.searching"),
                         ("tempo", "section.tempo"), ("dissolve", "style.dissolve"), ("lens", "style.lens"),
                         ("photo", "tempo.photo"), ("fade", "tempo.fade"), ("move", "tempo.move"),
                         ("nopreview", "remote.nopreview"), ("offline", "remote.offline"),
                         ("folders", "section.folders"), ("foldersNone", "folders.none"), ("add", "folders.add"),
                         ("subfolders", "folders.subfolders"), ("remove", "folders.remove"),
                         ("browseAdd", "remote.browse.add"), ("browseUp", "remote.browse.up"),
                         ("browsePlaces", "remote.browse.places"), ("browseCancel", "remote.browse.cancel"),
                         ("browseEmpty", "remote.browse.empty"),
                         ("filters", "section.filters"), ("filterOn", "filter.enabled"), ("listing", "filter.listing"),
                         ("reading", "filter.reading"), ("period", "filter.period"), ("from", "filter.from"),
                         ("to", "filter.to"), ("nodate", "filter.nodate"), ("years", "filter.years"),
                         ("seasons", "filter.seasons"), ("winter", "season.winter"), ("spring", "season.spring"),
                         ("summer", "season.summer"), ("autumn", "season.autumn"), ("tags", "filter.tags"),
                         ("tagsEmpty", "filter.tags.empty"), ("tagsSearch", "filter.tags.search"),
                         ("tagsMode", "filter.tags.mode"), ("anyof", "filter.tags.anyof"), ("allof", "filter.tags.allof"),
                         ("tagsMore", "remote.tags.more"), ("rating", "filter.rating"), ("ratingAny", "filter.rating.any"),
                         ("labels", "filter.labels"), ("matching", "filter.matching"), ("nocriteria", "filter.nocriteria"),
                         ("clear", "filter.clear"), ("reread", "filter.reread"),
                         ("hPhotos", "section.photos"), ("which", "photos.which"), ("random", "order.random"),
                         ("sequential", "order.sequential"), ("alphabetical", "order.alphabetical"),
                         ("folderOrder", "folders.order"), ("allPhotos", "photos.all"), ("perFolder", "photos.count"),
                         ("forget", "button.forget"), ("forgotten", "remote.forgotten")] {
            t[k] = L(key)
        }
        return t
    }()

    static let page: String = {
        let json = (try? JSONSerialization.data(withJSONObject: texts)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return pageTemplate
            .replacingOccurrences(of: "__LANG__", with: texts["lang"] ?? "en")
            .replacingOccurrences(of: "__T__", with: json.replacingOccurrences(of: "</", with: "<\\/"))
    }()

    private static let pageTemplate = #"""
    <!doctype html>
    <html lang="__LANG__">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <meta name="apple-mobile-web-app-capable" content="yes">
    <meta name="mobile-web-app-capable" content="yes">
    <meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
    <meta name="apple-mobile-web-app-title" content="TV Fotos">
    <title>TV Fotos</title>
    <style>
    :root { color-scheme: dark; --bg: #0b0b0c; --card: #18181b; --line: #2c2c31; --text: #f2f2f3;
            --dim: #9d9da6; --accent: #e8b04a; --stop: #d9484d; --chip: #26262b; }
    * { box-sizing: border-box; }
    body { margin: 0; background: var(--bg); color: var(--text);
           font: 17px/1.4 -apple-system, system-ui, sans-serif; -webkit-text-size-adjust: 100%;
           padding: calc(env(safe-area-inset-top) + 8px) 16px calc(env(safe-area-inset-bottom) + 32px); }
    main { max-width: 760px; margin: 0 auto; }
    h1 { font-size: 22px; margin: 10px 0 14px; }
    .screen { aspect-ratio: 16 / 9; background: #000; border: 1px solid var(--line); border-radius: 12px;
              overflow: hidden; display: flex; align-items: center; justify-content: center; color: var(--dim); }
    .screen img { width: 100%; height: 100%; object-fit: contain; display: block; }
    #status { margin: 14px 0 2px; min-height: 1.4em; }
    #dirty { color: var(--accent); font-size: 15px; }
    #offline { display: none; color: var(--stop); margin-top: 10px; }
    .buttons { display: flex; gap: 12px; margin: 16px 0 24px; }
    button, select, input[type=date], input[type=search] {
      font: inherit; color: var(--text); background: #232328; border: 1px solid var(--line);
      border-radius: 12px; padding: 10px 16px; }
    button { cursor: pointer; }
    button:disabled { opacity: .35; cursor: default; }
    button.big { flex: 1; font-size: 20px; font-weight: 600; padding: 20px 12px; border: 0; }
    #go { background: var(--accent); color: #1c1400; }
    #halt { background: var(--stop); }
    [hidden] { display: none !important; }
    section { background: var(--card); border: 1px solid var(--line); border-radius: 14px;
              padding: 4px 16px 16px; margin-bottom: 16px; }
    h2 { font-size: 13px; text-transform: uppercase; letter-spacing: .06em; color: var(--dim);
         font-weight: 600; margin: 14px 0 6px; }
    h3 { font-size: 15px; font-weight: 600; margin: 18px 0 8px; }
    .row { display: flex; gap: 14px; align-items: center; padding: 12px 0; }
    .row + .row { border-top: 1px solid var(--line); }
    .row .grow { flex: 1; min-width: 0; overflow-wrap: anywhere; }
    .dev { cursor: pointer; }
    .dot { flex: none; width: 22px; height: 22px; border-radius: 50%; border: 2px solid var(--dim); }
    .dev.on .dot { border: 7px solid var(--accent); }
    .detail, .small { color: var(--dim); font-size: 14px; }
    .x { flex: none; padding: 6px 12px; }
    .seg { display: flex; gap: 3px; padding: 3px; background: #000; border-radius: 10px; margin-top: 6px; }
    .seg button { flex: 1; border: 0; background: transparent; border-radius: 8px; padding: 10px; }
    .seg button.on { background: #34343a; }
    label.slider { display: block; margin: 18px 0 4px; }
    input[type=range] { width: 100%; accent-color: var(--accent); }
    .switch { display: flex; align-items: center; gap: 12px; padding: 12px 0; cursor: pointer; }
    .switch input { width: 22px; height: 22px; accent-color: var(--accent); flex: none; }
    .chips { display: flex; flex-wrap: wrap; gap: 8px; }
    .chip { padding: 8px 12px; border-radius: 999px; background: var(--chip); font-size: 15px; }
    .chip.on { background: var(--accent); color: #1c1400; border-color: transparent; }
    .dates { display: flex; gap: 12px; flex-wrap: wrap; }
    .dates label { display: flex; flex-direction: column; gap: 4px; font-size: 14px; color: var(--dim); }
    .browser { margin-top: 12px; border: 1px solid var(--line); border-radius: 12px; padding: 4px 12px 12px; background: #111114; }
    .browser .row { cursor: pointer; }
    .path { font-size: 14px; color: var(--dim); margin: 10px 0 4px; overflow-wrap: anywhere; }
    .actions { display: flex; gap: 10px; flex-wrap: wrap; margin-top: 12px; }
    .summary { font-weight: 600; margin-top: 18px; }
    #tagSearch { width: 100%; margin-bottom: 10px; }
    </style>
    </head>
    <body>
    <main>
    <h1>TV Fotos</h1>
    <div class="screen"><span id="nopreview"></span><img id="preview" alt="" hidden></div>
    <div id="offline"></div>
    <div id="status"></div>
    <div id="dirty" hidden></div>
    <div class="buttons"><button class="big" id="go"></button><button class="big" id="halt"></button></div>

    <section>
      <h2 id="hDevice"></h2>
      <div id="devices"></div>
      <button id="search"></button> <span class="small" id="searching"></span>
    </section>

    <section>
      <h2 id="hFolders"></h2>
      <div id="folders"></div>
      <label class="switch"><input type="checkbox" id="subfolders"><span id="lSubfolders"></span></label>
      <button id="addFolder"></button>
      <div class="browser" id="browser" hidden>
        <div class="path" id="browsePath"></div>
        <div id="browseDirs"></div>
        <div class="actions">
          <button id="browseUp"></button>
          <button id="browseAdd"></button>
          <button id="browseCancel"></button>
        </div>
      </div>
    </section>

    <section id="filterSection">
      <h2 id="hFilters"></h2>
      <label class="switch"><input type="checkbox" id="filterOn"><span id="lFilterOn"></span></label>
      <div id="filterBody"></div>
    </section>

    <section>
      <h2 id="hPhotos"></h2>
      <h3 id="hWhich"></h3>
      <div class="seg"><button id="pRandom"></button><button id="pSeq"></button></div>
      <h3 id="hFolderOrder"></h3>
      <div class="seg"><button id="fRandom"></button><button id="fSeq"></button></div>
      <label class="switch"><input type="checkbox" id="allPhotos"><span id="lAllPhotos"></span></label>
      <label class="slider" id="lPerGroup" for="perGroup"></label>
      <input type="range" id="perGroup" min="1" max="100" step="1">
      <div class="actions"><button id="forget"></button> <span class="small" id="forgotten"></span></div>
    </section>

    <section>
      <h2 id="hTempo"></h2>
      <div class="seg"><button id="dissolve"></button><button id="lens"></button></div>
      <label class="slider" id="lPhoto" for="photo"></label>
      <input type="range" id="photo" min="3" max="15" step="0.5">
      <label class="slider" id="lFade" for="fade"></label>
      <input type="range" id="fade" step="0.1">
    </section>
    </main>
    <script>
    const T = __T__;
    const $ = id => document.getElementById(id);
    let st = null, dragging = false, keys = {}, tagQuery = '', browsing = null;
    const num = v => Number(v).toLocaleString(T.lang, { minimumFractionDigits: 1, maximumFractionDigits: 1 });
    // Fills %ld, %@ and %.1f in order, like the app's strings.
    function fmt(s, ...args) {
      let i = 0;
      return s.replace(/%(\.1f|ld|@)/g, (m, k) => { const v = args[i++]; return k === '.1f' ? num(v) : String(v); });
    }
    function el(tag, cls, text) {
      const e = document.createElement(tag);
      if (cls) e.className = cls;
      if (text !== undefined) e.textContent = text;
      return e;
    }
    function chip(text, on, click) { const b = el('button', 'chip' + (on ? ' on' : ''), text); b.onclick = click; return b; }
    const changed = (name, value) => { const k = JSON.stringify(value); if (keys[name] === k) return false; keys[name] = k; return true; };
    const toggled = (list, v) => list.includes(v) ? list.filter(x => x !== v) : list.concat([v]);

    for (const [id, key] of [['nopreview', 'nopreview'], ['offline', 'offline'], ['dirty', 'dirty'], ['halt', 'stop'],
        ['hDevice', 'device'], ['search', 'search'], ['hTempo', 'tempo'], ['hPhotos', 'hPhotos'], ['hWhich', 'which'], ['pRandom', 'random'], ['pSeq', 'sequential'],
        ['hFolderOrder', 'folderOrder'], ['fRandom', 'random'], ['fSeq', 'alphabetical'], ['lAllPhotos', 'allPhotos'], ['forget', 'forget'], ['dissolve', 'dissolve'], ['lens', 'lens'],
        ['hFolders', 'folders'], ['lSubfolders', 'subfolders'], ['addFolder', 'add'], ['browseUp', 'browseUp'],
        ['browseAdd', 'browseAdd'], ['browseCancel', 'browseCancel'], ['hFilters', 'filters'], ['lFilterOn', 'filterOn']]) {
      $(id).textContent = T[key];
    }

    async function call(path, body) {
      try {
        const r = body === undefined
          ? await fetch(path, { cache: 'no-store' })
          : await fetch(path, { method: 'POST', headers: { 'X-TV-Fotos': '1', 'Content-Type': 'application/json' },
                                body: JSON.stringify(body) });
        if (!r.ok) throw new Error(r.status);
        st = await r.json();
        $('offline').style.display = 'none';
        render();
      } catch (e) {
        $('offline').style.display = 'block';
      }
    }

    function render() {
      $('status').textContent = st.status;
      $('dirty').hidden = !(st.running && st.dirty);
      $('go').textContent = st.running ? T.restart : T.start;
      $('go').hidden = st.running && !st.dirty;
      $('go').disabled = !st.canStart;
      $('halt').disabled = !st.running;
      renderDevices();
      renderFolders();
      renderFilters();
      renderTempo();
      renderPhotos();
      if (!st.running) { $('preview').hidden = true; $('nopreview').hidden = false; }
    }

    function renderDevices() {
      if (!changed('devices', [st.devices, st.deviceID, st.searching])) return;
      const box = $('devices');
      box.textContent = '';
      if (!st.devices.length && !st.searching) box.append(el('div', 'small', T.none));
      for (const d of st.devices) {
        const row = el('div', 'row dev' + (d.id === st.deviceID ? ' on' : ''));
        const text = el('div', 'grow');
        text.append(el('div', '', d.name), el('div', 'detail', d.detail));
        row.append(el('span', 'dot'), text);
        row.onclick = () => call('/settings', { deviceID: d.id });
        box.append(row);
      }
      $('search').disabled = st.searching;
      $('searching').textContent = st.searching ? T.searching : '';
    }

    function renderFolders() {
      $('subfolders').checked = st.subfolders;
      if (!changed('folders', st.folders)) return;
      const box = $('folders');
      box.textContent = '';
      if (!st.folders.length) box.append(el('div', 'small', T.foldersNone));
      for (const p of st.folders) {
        const row = el('div', 'row');
        const x = el('button', 'x', '✕');
        x.title = T.remove;
        x.setAttribute('aria-label', T.remove);
        x.onclick = () => call('/folders', { remove: p });
        row.append(el('div', 'grow', p), x);
        box.append(row);
      }
    }
    $('subfolders').onchange = () => call('/folders', { subfolders: $('subfolders').checked });

    async function browse(path) {
      try {
        const r = await fetch('/browse?path=' + encodeURIComponent(path), { cache: 'no-store' });
        browsing = await r.json();
      } catch (e) { return; }
      $('browser').hidden = false;
      $('addFolder').hidden = true;
      $('browsePath').textContent = browsing.path || T.browsePlaces;
      $('browseUp').hidden = browsing.parent === null;
      $('browseAdd').disabled = !browsing.path || st.folders.includes(browsing.path);
      const box = $('browseDirs');
      box.textContent = '';
      if (!browsing.dirs.length) box.append(el('div', 'small', T.browseEmpty));
      for (const d of browsing.dirs) {
        const row = el('div', 'row');
        row.append(el('span', '', '📁'), el('div', 'grow', d.name), el('span', 'small', '›'));
        row.onclick = () => browse(d.path);
        box.append(row);
      }
    }
    function closeBrowser() { $('browser').hidden = true; $('addFolder').hidden = false; browsing = null; }
    $('addFolder').onclick = () => browse('');
    $('browseUp').onclick = () => browse(browsing.parent || '');
    $('browseCancel').onclick = closeBrowser;
    $('browseAdd').onclick = async () => { await call('/folders', { add: browsing.path }); closeBrowser(); };

    function sendFilter(change) {
      const f = JSON.parse(JSON.stringify(st.filter));
      change(f);
      call('/filter', { filter: f });
    }
    const hasCriteria = f => !!(f.from || f.to || f.years.length || f.seasons.length || f.tags.length || f.minRating > 0 || f.labels.length);

    function renderFilters() {
      const f = st.filter, fc = st.facets, pr = st.progress;
      $('filterOn').checked = f.enabled;
      // Leave the section alone while a date or the tag search is being edited.
      const active = document.activeElement;
      if (active && $('filterBody').contains(active) && active.tagName === 'INPUT') return;
      if (!changed('filters', [f, fc, pr])) return;
      const body = $('filterBody');
      body.textContent = '';
      if (!f.enabled) return;

      if (pr.running) body.append(el('div', 'small', pr.total ? fmt(T.reading, pr.done, pr.total) : T.listing));

      const period = !!(f.from || f.to);
      const pl = el('label', 'switch');
      const pc = el('input'); pc.type = 'checkbox'; pc.checked = period;
      pc.onchange = () => sendFilter(x => {
        const today = new Date().toISOString().slice(0, 10);
        if (pc.checked) { x.from = fc.firstDate || today; x.to = fc.lastDate || today; } else { delete x.from; delete x.to; }
      });
      pl.append(pc, el('span', '', T.period));
      body.append(pl);
      if (period) {
        const dates = el('div', 'dates');
        for (const [k, label] of [['from', T.from], ['to', T.to]]) {
          const l = el('label', '', label);
          const i = el('input'); i.type = 'date'; i.value = f[k] || '';
          i.onchange = () => { if (i.value) sendFilter(x => { x[k] = i.value; }); };
          l.append(i);
          dates.append(l);
        }
        body.append(dates);
      }
      if (fc.withoutDate > 0 && (period || f.years.length || f.seasons.length)) body.append(el('div', 'small', fmt(T.nodate, fc.withoutDate)));

      if (fc.years.length) {
        body.append(el('h3', '', T.years));
        const c = el('div', 'chips');
        for (const [y, n] of fc.years) c.append(chip(y + ' · ' + n, f.years.includes(y), () => sendFilter(x => { x.years = toggled(x.years, y); })));
        body.append(c);
      }

      body.append(el('h3', '', T.seasons));
      const sc = el('div', 'chips');
      for (const s of ['winter', 'spring', 'summer', 'autumn']) sc.append(chip(T[s], f.seasons.includes(s), () => sendFilter(x => { x.seasons = toggled(x.seasons, s); })));
      body.append(sc);

      body.append(el('h3', '', T.tags));
      if (!fc.tags.length && !f.tags.length) {
        body.append(el('div', 'small', T.tagsEmpty));
      } else {
        const search = el('input'); search.type = 'search'; search.id = 'tagSearch'; search.placeholder = T.tagsSearch; search.value = tagQuery;
        const tc = el('div', 'chips');
        search.oninput = () => { tagQuery = search.value; renderTags(tc); };
        body.append(search, tc);
        renderTags(tc);
        if (f.tags.length > 1) {
          body.append(el('div', 'small', T.tagsMode));
          const seg = el('div', 'seg');
          for (const [all, label] of [[false, T.anyof], [true, T.allof]]) {
            const b = el('button', f.allTags === all ? 'on' : '', label);
            b.onclick = () => sendFilter(x => { x.allTags = all; });
            seg.append(b);
          }
          body.append(seg);
        }
      }

      body.append(el('h3', '', T.rating));
      const sel = el('select');
      for (let n = 0; n <= 5; n++) {
        const o = el('option', '', n === 0 ? T.ratingAny : '★'.repeat(n) + (n < 5 ? ' +' : ''));
        o.value = n; o.selected = f.minRating === n;
        sel.append(o);
      }
      sel.onchange = () => sendFilter(x => { x.minRating = Number(sel.value); });
      body.append(sel);

      if (fc.labels.length) {
        body.append(el('h3', '', T.labels));
        const lc = el('div', 'chips');
        for (const l of fc.labels) lc.append(chip(l.name + ' · ' + l.count, f.labels.includes(l.key), () => sendFilter(x => { x.labels = toggled(x.labels, l.key); })));
        body.append(lc);
      }

      body.append(hasCriteria(f) ? el('div', 'summary', fmt(T.matching, fc.matching, fc.indexed)) : el('div', 'small summary', T.nocriteria));
      const actions = el('div', 'actions');
      const clear = el('button', '', T.clear);
      clear.disabled = !hasCriteria(f);
      clear.onclick = () => sendFilter(x => { delete x.from; delete x.to; x.years = []; x.seasons = []; x.tags = []; x.allTags = false; x.minRating = 0; x.labels = []; });
      const reread = el('button', '', T.reread);
      reread.disabled = pr.running;
      reread.onclick = () => call('/reread', {});
      actions.append(clear, reread);
      body.append(actions);
    }
    $('filterOn').onchange = () => sendFilter(x => { x.enabled = $('filterOn').checked; });

    // Chosen tags first, then the ones matching the search, or the most used ones.
    function renderTags(box) {
      const f = st.filter, all = st.facets.tags, q = tagQuery.trim().toLowerCase();
      box.textContent = '';
      const chosen = all.filter(t => f.tags.includes(t.key));
      for (const k of f.tags) if (!all.some(t => t.key === k)) chosen.push({ key: k, name: k, count: 0 });
      const rest = all.filter(t => !f.tags.includes(t.key) && (!q || t.name.toLowerCase().includes(q)));
      const shown = q ? rest : rest.slice().sort((a, b) => b.count - a.count).slice(0, 40);
      for (const t of chosen.concat(shown)) {
        box.append(chip(t.name + (t.count ? ' · ' + t.count : ''), f.tags.includes(t.key),
                        () => { tagQuery = ''; sendFilter(x => { x.tags = toggled(x.tags, t.key); }); }));
      }
      if (!q && rest.length > shown.length) box.append(el('div', 'small', fmt(T.tagsMore, rest.length - shown.length)));
    }

    function renderTempo() {
      const lens = st.transition === 'lens';
      $('dissolve').className = lens ? '' : 'on';
      $('lens').className = lens ? 'on' : '';
      if (!dragging) {
        $('fade').min = lens ? 1 : 0.5;
        $('fade').max = lens ? 6 : 3;
        $('photo').value = st.secondsPerPhoto;
        $('fade').value = st.fade;
        labels();
      }
    }
    function renderPhotos() {
      $('pRandom').className = st.photoOrder === 'random' ? 'on' : '';
      $('pSeq').className = st.photoOrder === 'random' ? '' : 'on';
      $('fRandom').className = st.folderOrder === 'random' ? 'on' : '';
      $('fSeq').className = st.folderOrder === 'random' ? '' : 'on';
      const all = st.perGroup <= 0;
      $('allPhotos').checked = all;
      $('perGroup').hidden = all; $('lPerGroup').hidden = all;
      if (!dragging) { $('perGroup').value = all ? 15 : st.perGroup; $('lPerGroup').textContent = fmt(T.perFolder, $('perGroup').value); }
    }
    $('pRandom').onclick = () => call('/settings', { photoOrder: 'random' });
    $('pSeq').onclick = () => call('/settings', { photoOrder: 'sequential' });
    $('fRandom').onclick = () => call('/settings', { folderOrder: 'random' });
    $('fSeq').onclick = () => call('/settings', { folderOrder: 'sequential' });
    $('allPhotos').onchange = () => call('/settings', { perGroup: $('allPhotos').checked ? 0 : 15 });
    $('perGroup').addEventListener('input', () => { dragging = true; $('lPerGroup').textContent = fmt(T.perFolder, $('perGroup').value); });
    $('perGroup').addEventListener('change', () => { dragging = false; call('/settings', { perGroup: Number($('perGroup').value) }); });
    $('forget').onclick = async () => { await call('/forget', {}); $('forgotten').textContent = T.forgotten; setTimeout(() => { $('forgotten').textContent = ''; }, 4000); };
    function labels() {
      $('lPhoto').textContent = fmt(T.photo, $('photo').value);
      $('lFade').textContent = fmt(st && st.transition === 'lens' ? T.move : T.fade, $('fade').value);
    }
    for (const id of ['photo', 'fade']) {
      $(id).addEventListener('input', () => { dragging = true; labels(); });
      $(id).addEventListener('change', () => {
        dragging = false;
        call('/settings', id === 'photo' ? { secondsPerPhoto: Number($('photo').value) } : { fade: Number($('fade').value) });
      });
    }
    $('go').onclick = () => call('/start', {});
    $('halt').onclick = () => call('/stop', {});
    $('search').onclick = () => call('/discover', {});
    $('dissolve').onclick = () => call('/settings', { transition: 'dissolve' });
    $('lens').onclick = () => call('/settings', { transition: 'lens' });

    function refreshPreview(again) {
      if (!st || !st.running || document.hidden) return;
      const img = new Image();
      img.onload = () => { $('preview').src = img.src; $('preview').hidden = false; $('nopreview').hidden = true; };
      // The app only makes previews while a page asks: the first answer may be empty.
      img.onerror = () => { if (!again) setTimeout(() => refreshPreview(true), 700); };
      img.src = '/preview.jpg?' + Date.now();
    }
    call('/state');
    setInterval(() => { if (!document.hidden && !dragging) call('/state'); }, 2000);
    setInterval(() => refreshPreview(), 3000);
    document.addEventListener('visibilitychange', () => { if (!document.hidden) { call('/state'); refreshPreview(); } });
    </script>
    </body>
    </html>
    """#
}
