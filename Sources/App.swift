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
    @Published var settings = Settings.load() { didSet { settingsChanged(from: oldValue) } }
    @Published var devices: [Device] = []
    @Published var searching = false
    @Published var running = false
    @Published var dirty = false
    @Published var status = ""
    @Published var indexProgress = PhotoIndex.Progress()
    @Published var facets = PhotoFacets()

    private let index = PhotoIndex.shared
    private let facetQueue = DispatchQueue(label: "dk.fo-to.tvfotos.facets", qos: .userInitiated)
    private var facetGeneration = 0
    private var producer: StreamProducer?
    private var server: StreamServer?
    private var controller: DLNAController?
    private var screenShow: ScreenShow?
    private var airPlay: AirPlayShow?
    private var cast: CastClient?
    private var chunkQueue: ChunkQueue?

    init() {
        status = L("status.stopped")
        index.onChange = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.indexProgress = self.index.progress
                self.refreshFacets()
            }
        }
        if settings.filter.enabled { readPhotoData() }
        discover()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.discover() }
    }

    private func settingsChanged(from old: Settings) {
        guard settings != old else { return }
        settings.save()
        // Hiding a tag only tidies the list, so it does not change a running show.
        var now = settings, before = old
        now.hiddenTags = []
        before.hiddenTags = []
        if running, now != before { dirty = true }

        let filter = settings.filter
        if !filter.enabled {
            if old.filter.enabled { index.cancel() }
        } else if !old.filter.enabled || settings.folders != old.folders || settings.includeSubfolders != old.includeSubfolders {
            readPhotoData()
        } else if filter != old.filter {
            refreshFacets()
        }
    }

    /// Looks for new and changed photos, and reads what the filters need from them.
    func readPhotoData() {
        indexProgress.running = true
        index.update(settings)
        refreshFacets()
    }

    private func refreshFacets() {
        guard settings.filter.enabled else { return }
        facetGeneration += 1
        let generation = facetGeneration
        let filter = settings.filter
        facetQueue.async { [index] in
            let snap = index.snapshot
            let facets = PhotoFacets(files: snap.files, entries: snap.entries, filter: filter)
            DispatchQueue.main.async {
                if generation == self.facetGeneration { self.facets = facets }
            }
        }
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
        // New photos found now join the next start of a filtered show.
        if settings.filter.enabled && !indexProgress.running { readPhotoData() }
        DispatchQueue.global(qos: .userInitiated).async {
            let library = PhotoLibrary(settings: settings)
            library.scan()
            appLog("scan: \(library.folders.count) folders for \(device.name)")
            DispatchQueue.main.async {
                // A later start (double click, autostart) wins; drop this one.
                guard self.running, gen == self.generation else { return }
                if library.folders.isEmpty {
                    self.running = false
                    self.status = settings.filter.isActive ? L("error.nomatch") : L("error.nophotos")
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

            FilterSection()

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

struct FilterSection: View {
    @EnvironmentObject var m: Model
    @State private var choosingTags = false

    private static let days: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private var filter: PhotoFilter { m.settings.filter }

    var body: some View {
        Section(L("section.filters")) {
            Toggle(L("filter.enabled"), isOn: $m.settings.filter.enabled)
            if filter.enabled {
                progress
                period
                years
                seasons
                tags
                Picker(L("filter.rating"), selection: $m.settings.filter.minRating) {
                    Text(L("filter.rating.any")).tag(0)
                    ForEach(1...5, id: \.self) { n in
                        Text(verbatim: String(repeating: "★", count: n) + (n < 5 ? " +" : "")).tag(n)
                    }
                }
                labels
                summary
            }
        }
        .sheet(isPresented: $choosingTags) { TagPicker().environmentObject(m) }
    }

    @ViewBuilder private var progress: some View {
        let p = m.indexProgress
        if p.running && p.total == 0 {
            HStack {
                ProgressView().controlSize(.small)
                Text(L("filter.listing")).font(.callout)
            }
        } else if p.running {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: Double(p.done), total: Double(max(p.total, 1)))
                Text(L("filter.reading", p.done, p.total)).font(.callout)
                // Only worth explaining when new data is really being read, not on a routine check.
                if p.reading > 20 { Text(L("filter.reading.note")).font(.caption).foregroundStyle(.secondary) }
            }
        } else if p.total == 0 {
            Text(L("filter.nophotos")).font(.caption).foregroundStyle(.orange)
        }
        if p.unreadable > 0 {
            Text(L("filter.unreadable", p.unreadable)).font(.caption).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var period: some View {
        Toggle(L("filter.period"), isOn: Binding(
            get: { filter.from != nil || filter.to != nil },
            set: { on in
                let today = Self.days.string(from: Date())
                m.settings.filter.from = on ? (m.facets.firstDate ?? today) : nil
                m.settings.filter.to = on ? (m.facets.lastDate ?? today) : nil
            }))
        if filter.from != nil || filter.to != nil {
            HStack {
                DatePicker(L("filter.from"), selection: day(\.from), displayedComponents: .date)
                DatePicker(L("filter.to"), selection: day(\.to), displayedComponents: .date)
            }
        }
        if m.facets.withoutDate > 0, filter.from != nil || filter.to != nil || !filter.years.isEmpty || !filter.seasons.isEmpty {
            Text(L("filter.nodate", m.facets.withoutDate)).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func day(_ key: WritableKeyPath<PhotoFilter, String?>) -> Binding<Date> {
        Binding(get: { Self.days.date(from: filter[keyPath: key] ?? "") ?? Date() },
                set: { m.settings.filter[keyPath: key] = Self.days.string(from: $0) })
    }

    private func member<T: Hashable>(_ key: WritableKeyPath<PhotoFilter, Set<T>>, _ value: T) -> Binding<Bool> {
        Binding(get: { filter[keyPath: key].contains(value) },
                set: { on in
                    if on { m.settings.filter[keyPath: key].insert(value) } else { m.settings.filter[keyPath: key].remove(value) }
                })
    }

    private func grid<Content: View>(_ title: String, minimum: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), alignment: .leading)], alignment: .leading, content: content)
        }
    }

    @ViewBuilder private var years: some View {
        if !m.facets.years.isEmpty {
            grid(L("filter.years"), minimum: 104) {
                ForEach(m.facets.years, id: \.year) { y in
                    Toggle(isOn: member(\.years, y.year)) { Text(verbatim: "\(y.year) · \(y.count)") }
                        .toggleStyle(.button)
                }
            }
        }
    }

    private var seasons: some View {
        grid(L("filter.seasons"), minimum: 90) {
            ForEach(Season.allCases, id: \.self) { s in
                Toggle(L("season.\(s.rawValue)"), isOn: member(\.seasons, s)).toggleStyle(.button)
            }
        }
    }

    @ViewBuilder private var tags: some View {
        HStack {
            Text(L("filter.tags"))
            Spacer()
            if m.facets.tags.isEmpty && filter.tags.isEmpty {
                Text(L("filter.tags.empty")).foregroundStyle(.secondary)
            } else {
                Text(verbatim: chosenTags).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Button(L("filter.tags.choose")) { choosingTags = true }
            }
        }
        if filter.tags.count > 1 {
            Picker(L("filter.tags.mode"), selection: $m.settings.filter.allTags) {
                Text(L("filter.tags.anyof")).tag(false)
                Text(L("filter.tags.allof")).tag(true)
            }
            .pickerStyle(.segmented)
        }
    }

    private var chosenTags: String {
        if filter.tags.isEmpty { return L("filter.tags.nothing") }
        return filter.tags.map { key in m.facets.tags.first { $0.key == key }?.name ?? key }
            .sorted(by: naturalLess).joined(separator: ", ")
    }

    @ViewBuilder private var labels: some View {
        if !m.facets.labels.isEmpty {
            grid(L("filter.labels"), minimum: 170) {
                ForEach(m.facets.labels) { l in
                    Toggle(isOn: member(\.labels, l.key)) { Text(verbatim: "\(l.name) · \(l.count)") }
                        .toggleStyle(.button)
                }
            }
        }
    }

    @ViewBuilder private var summary: some View {
        if filter.hasCriteria {
            Text(L("filter.matching", m.facets.matching, m.facets.indexed)).fontWeight(.semibold)
        } else {
            Text(L("filter.nocriteria")).font(.caption).foregroundStyle(.secondary)
        }
        HStack {
            Button(L("filter.clear")) { m.settings.filter = PhotoFilter(enabled: true) }
                .disabled(!filter.hasCriteria)
            Button(L("filter.reread")) { m.readPhotoData() }
                .disabled(m.indexProgress.running)
        }
    }
}

struct TagPicker: View {
    @EnvironmentObject var m: Model
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var showHidden = false

    private var rows: [PhotoFacets.Item] {
        m.facets.tags.filter { tag in
            (showHidden || !m.settings.hiddenTags.contains(tag.key))
                && (search.isEmpty || tag.name.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(L("filter.tags.search"), text: $search).textFieldStyle(.roundedBorder)
            List(rows) { tag in
                HStack {
                    Toggle(isOn: Binding(
                        get: { m.settings.filter.tags.contains(tag.key) },
                        set: { on in
                            if on { m.settings.filter.tags.insert(tag.key) } else { m.settings.filter.tags.remove(tag.key) }
                        })) {
                        Text(verbatim: tag.name)
                    }
                    Spacer()
                    Text(verbatim: "\(tag.count)").foregroundStyle(.secondary).monospacedDigit()
                    hideButton(tag)
                }
            }
            HStack {
                let hidden = m.facets.tags.filter { m.settings.hiddenTags.contains($0.key) }.count
                if hidden > 0 { Toggle(L("filter.tags.showhidden", hidden), isOn: $showHidden) }
                Spacer()
                Button(L("filter.tags.done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 460, height: 520)
    }

    private func hideButton(_ tag: PhotoFacets.Item) -> some View {
        let hidden = m.settings.hiddenTags.contains(tag.key)
        return Button {
            if hidden {
                m.settings.hiddenTags.remove(tag.key)
            } else {
                m.settings.hiddenTags.insert(tag.key)
                m.settings.filter.tags.remove(tag.key)
            }
        } label: {
            Image(systemName: hidden ? "eye" : "eye.slash")
        }
        .buttonStyle(.borderless)
        .help(hidden ? L("filter.tags.unhide") : L("filter.tags.hide"))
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
        PhotoIndex.shared.save()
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
