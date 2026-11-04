// TV Fotos: shows an endless slideshow of your photo folders on a TV or a display.
import AppKit
import SwiftUI

struct Device: Identifiable, Hashable {
    enum Kind: String { case dlna, screen, airplay, cast }
    let id: String
    let name: String
    let detail: String
    let kind: Kind
    var dlna: DLNARenderer?
    var screenIndex: Int?
    var bonjour: BonjourDevice?

    var isNetwork: Bool { kind != .screen }

    var symbol: String {
        switch kind {
        case .dlna: return "tv"
        case .screen: return "display"
        case .airplay: return "airplayvideo"
        case .cast: return "tv.and.mediabox"
        }
    }
}

final class Model: ObservableObject {
    @Published var settings = Settings.load() { didSet { if settings != oldValue { settings.save(); if running { dirty = true } } } }
    @Published var devices: [Device] = []
    @Published var searching = false
    @Published var running = false
    @Published var dirty = false
    @Published var status = ""

    private var producer: StreamProducer?
    private var server: StreamServer?
    private var controller: DLNAController?
    private var screenShow: ScreenShow?
    private var airPlay: AirPlayShow?
    private var cast: CastClient?
    private var chunkQueue: ChunkQueue?

    init() {
        status = L("status.stopped")
        discover()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.discover() }
    }

    var selected: Device? { devices.first { $0.id == settings.deviceID } ?? devices.first }

    func discover() {
        searching = true
        let screens = NSScreen.screens.enumerated().map { i, s in
            Device(id: "screen:\(s.localizedName)", name: s.localizedName,
                   detail: L("device.screen.detail", Int(s.frame.width * s.backingScaleFactor),
                             Int(s.frame.height * s.backingScaleFactor)),
                   kind: .screen, screenIndex: i)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var tvs: [Device] = [], airplay: [Device] = [], casts: [Device] = []
            let g = DispatchGroup()
            DispatchQueue.global().async(group: g) {
                tvs = SSDP.discover().map {
                    Device(id: "dlna:\($0.host)", name: $0.name, detail: "DLNA · \($0.model) · \($0.host)", kind: .dlna, dlna: $0)
                }
            }
            DispatchQueue.global().async(group: g) {
                airplay = Bonjour.airplayVideo().map {
                    Device(id: "airplay:\($0.name)", name: $0.name, detail: "AirPlay · \($0.model)", kind: .airplay, bonjour: $0)
                }
            }
            DispatchQueue.global().async(group: g) {
                casts = Bonjour.chromecasts().map {
                    Device(id: "cast:\($0.name)", name: $0.name, detail: "Google Cast · \($0.model)", kind: .cast, bonjour: $0)
                }
            }
            g.wait()
            appLog("found: " + (tvs + airplay + casts + screens).map { "\($0.name) [\($0.kind)]" }.joined(separator: ", "))
            DispatchQueue.main.async {
                self.devices = tvs + airplay + casts + screens
                self.searching = false
                if self.settings.deviceID == nil || !self.devices.contains(where: { $0.id == self.settings.deviceID }) {
                    if let first = self.devices.first, self.settings.deviceID == nil { self.settings.deviceID = first.id }
                }
            }
        }
    }

    func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = L("folders.add.prompt")
        panel.message = L("folders.add.message")
        if panel.runModal() == .OK {
            for url in panel.urls where !settings.folders.contains(where: { $0.path == url.path }) {
                settings.folders.append(FolderRef.from(url))
            }
        }
    }

    private var generation = 0

    func start() {
        stop()
        guard let device = selected else { return }
        generation += 1
        let gen = generation
        let settings = self.settings
        running = true
        dirty = false
        status = L("status.scanning")
        DispatchQueue.global(qos: .userInitiated).async {
            let library = PhotoLibrary(settings: settings)
            library.scan()
            appLog("scan: \(library.folders.count) folders for \(device.name)")
            DispatchQueue.main.async {
                // A later start (double click, autostart) wins; drop this one.
                guard self.running, gen == self.generation else { return }
                if library.folders.isEmpty {
                    self.running = false
                    self.status = L("error.nophotos")
                    return
                }
                switch device.kind {
                case .screen: self.startScreen(device, settings, library)
                case .dlna: self.startDLNA(device, settings, library)
                case .airplay, .cast: self.startHLS(device, settings, library)
                }
            }
        }
    }

    private func groupStatus(_ device: Device, _ folder: String) {
        DispatchQueue.main.async {
            self.status = L("status.playing", device.name, (folder as NSString).lastPathComponent)
        }
    }

    private func startScreen(_ device: Device, _ settings: Settings, _ library: PhotoLibrary) {
        let screens = NSScreen.screens
        guard let i = device.screenIndex, i < screens.count else { return }
        let show = ScreenShow(screen: screens[i], settings: settings, library: library)
        show.onGroup = { [weak self] f in self?.groupStatus(device, f) }
        show.onEnd = { [weak self] in
            guard let self, self.screenShow === show else { return }
            self.screenShow = nil
            self.running = false
            self.status = L("status.stopped")
        }
        screenShow = show
        show.start()
    }

    private func startDLNA(_ device: Device, _ settings: Settings, _ library: PhotoLibrary) {
        guard let r = device.dlna else { return }
        let q = ChunkQueue()
        let srv = StreamServer(queue: q)
        srv.onLog = { appLog($0) }
        do { try srv.start() } catch {
            running = false; status = L("error.server"); return
        }
        let p = StreamProducer(settings: settings, library: library, queue: q,
                               format: .make(settings.quality, hls: false))
        p.onGroup = { [weak self] f in appLog("group: \(f)"); self?.groupStatus(device, f) }
        p.onError = { [weak self] e in DispatchQueue.main.async { self?.status = e } }
        p.start()
        let c = DLNAController(renderer: r)
        c.onLog = { appLog($0) }
        chunkQueue = q; server = srv; producer = p; controller = c
        status = L("status.starting", device.name)
        DispatchQueue.global(qos: .userInitiated).async {
            // A few seconds of video ready before the TV starts reading.
            while q.writeIndex < 4 && self.producer === p { Thread.sleep(forTimeInterval: 0.3) }
            guard self.producer === p, let ip = localAddress(toward: r.host),
                  let url = URL(string: "http://\(ip):\(srv.port)/fotos.ts") else { return }
            appLog("play \(url) on \(r.name)")
            let ok = c.play(url, title: L("app.name"))
            DispatchQueue.main.async {
                if ok { c.startWatchdog(title: L("app.name")) } else { self.status = L("error.tvrefused", r.name) }
            }
        }
    }

    /// AirPlay and Chromecast pull a live HLS stream from this Mac.
    private func startHLS(_ device: Device, _ settings: Settings, _ library: PhotoLibrary) {
        let q = ChunkQueue(maxAhead: 30, keep: 24)
        let srv = StreamServer(queue: q, hls: true)
        srv.onLog = { appLog($0) }
        do { try srv.start() } catch {
            running = false; status = L("error.server"); return
        }
        let p = StreamProducer(settings: settings, library: library, queue: q,
                               format: .make(settings.quality, hls: true))
        p.onGroup = { [weak self] f in appLog("group: \(f)"); self?.groupStatus(device, f) }
        p.onError = { [weak self] e in DispatchQueue.main.async { self?.status = e } }
        p.start()
        chunkQueue = q; server = srv; producer = p
        status = L("status.starting", device.name)
        // The receiver fetches the stream itself, so use this Mac's address on the home network.
        guard let ip = localAddress(toward: "8.8.8.8"),
              let url = URL(string: "http://\(ip):\(srv.port)/live.m3u8") else { return }
        appLog("HLS at \(url) for \(device.name)")
        if device.kind == .airplay {
            let show = AirPlayShow(url: url, target: device.name)
            show.onEnd = { [weak self] in
                guard let self, self.airPlay === show else { return }
                self.stop()
            }
            airPlay = show
            // AVPlayer gives up on an empty playlist: wait for a few segments first.
            DispatchQueue.global().async {
                while q.writeIndex < 4 && self.producer === p { Thread.sleep(forTimeInterval: 0.3) }
                DispatchQueue.main.async { if self.airPlay === show { show.start() } }
            }
        } else if let b = device.bonjour {
            let c = CastClient(endpoint: b.endpoint)
            c.onLog = { appLog($0) }
            c.onFailure = { [weak self] e in
                appLog("cast failed: \(e)")
                DispatchQueue.main.async { self?.status = L("error.cast", device.name) }
            }
            cast = c
            // Give the producer a head start of a few segments.
            DispatchQueue.global().async {
                while q.writeIndex < 4 && self.producer === p { Thread.sleep(forTimeInterval: 0.3) }
                if self.producer === p { c.play(url, title: L("app.name")) }
            }
        }
    }

    func stop() {
        let a = airPlay
        airPlay = nil
        a?.stop()
        cast?.stop()
        cast = nil
        producer?.stop()
        server?.stop()
        let c = controller
        DispatchQueue.global().async { c?.stop() }
        screenShow?.stop()
        producer = nil; server = nil; controller = nil; screenShow = nil; chunkQueue = nil
        if running { status = L("status.stopped") }
        running = false
        dirty = false
    }
}

struct ContentView: View {
    @EnvironmentObject var m: Model

    var body: some View {
        Form {
            Section(L("section.device")) {
                if m.devices.isEmpty && !m.searching {
                    Text(L("device.none")).foregroundStyle(.secondary)
                }
                ForEach(m.devices) { d in
                    HStack {
                        Image(systemName: m.selected?.id == d.id ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(Color.accentColor)
                        Image(systemName: d.symbol).frame(width: 22)
                        VStack(alignment: .leading) {
                            Text(verbatim: d.name)
                            Text(verbatim: d.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { m.settings.deviceID = d.id }
                }
                HStack {
                    Button(L("device.search")) { m.discover() }.disabled(m.searching)
                    if m.searching { ProgressView().controlSize(.small); Text(L("device.searching")).foregroundStyle(.secondary) }
                }
                if m.selected?.kind == .airplay {
                    Text(L("airplay.note")).font(.caption).foregroundStyle(.secondary)
                }
                if m.selected?.isNetwork == true {
                    Picker(L("quality"), selection: $m.settings.quality) {
                        Text(L("quality.uhd")).tag(Quality.uhdHEVC)
                        Text(L("quality.fhd")).tag(Quality.fhdH264)
                    }
                }
            }

            Section(L("section.folders")) {
                if m.settings.folders.isEmpty {
                    Text(L("folders.none")).foregroundStyle(.secondary)
                }
                ForEach(m.settings.folders, id: \.path) { f in
                    HStack {
                        Image(systemName: "folder")
                        Text(verbatim: f.path).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { m.settings.folders.removeAll { $0.path == f.path } } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(L("folders.remove"))
                    }
                }
                Button(L("folders.add")) { m.addFolders() }
                Toggle(L("folders.subfolders"), isOn: $m.settings.includeSubfolders)
            }

            Section(L("section.photos")) {
                Toggle(L("photos.all"), isOn: Binding(get: { m.settings.perGroup <= 0 },
                                                      set: { m.settings.perGroup = $0 ? 0 : 15 }))
                if m.settings.perGroup > 0 {
                    Stepper(L("photos.count", m.settings.perGroup), value: $m.settings.perGroup, in: 1...200)
                }
                Picker(L("photos.which"), selection: $m.settings.photoOrder) {
                    Text(L("order.random")).tag(Order.random)
                    Text(L("order.sequential")).tag(Order.sequential)
                }
                .pickerStyle(.segmented)
                Picker(L("folders.order"), selection: $m.settings.folderOrder) {
                    Text(L("order.random")).tag(Order.random)
                    Text(L("order.alphabetical")).tag(Order.sequential)
                }
                .pickerStyle(.segmented)
                Text(L("photos.shown.note")).font(.caption).foregroundStyle(.secondary)
            }

            Section(L("section.tempo")) {
                VStack(alignment: .leading) {
                    Text(L("tempo.photo", m.settings.secondsPerPhoto))
                    Slider(value: $m.settings.secondsPerPhoto, in: 3...15, step: 0.5)
                }
                VStack(alignment: .leading) {
                    Text(L("tempo.fade", m.settings.fade))
                    Slider(value: $m.settings.fade, in: 0.5...3, step: 0.1)
                }
            }

            Section {
                HStack {
                    Button { m.start() } label: {
                        Label(m.running ? L("button.restart") : L("button.start"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(m.selected == nil || m.settings.folders.isEmpty)
                    Button { m.stop() } label: { Label(L("button.stop"), systemImage: "stop.fill") }
                        .disabled(!m.running)
                }
                Text(verbatim: m.status).font(.callout).textSelection(.enabled)
                if m.dirty {
                    Text(L("status.dirty")).font(.caption).foregroundStyle(.orange)
                }
                Button(L("button.forget")) { PhotoLibrary.forgetShown() }.buttonStyle(.link)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 580, minHeight: 700)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: Model?

    // Built with swiftc rather than Xcode, so make it a regular windowed app explicitly.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        model?.stop()
        Thread.sleep(forTimeInterval: 0.5)  // let the Stop command reach the TV
    }
}

@main
struct TVFotosApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = Model()

    var body: some Scene {
        WindowGroup(L("app.name")) {
            ContentView().environmentObject(model).onAppear {
                delegate.model = model
                // `--autostart` starts the show with the saved settings (handy for testing).
                if CommandLine.arguments.contains("--autostart") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { model.start() }
                }
            }
        }
        .windowResizability(.contentMinSize)
    }
}
