// Settings, the photo library scan and the choice of which photos to show next.
import Foundation

let supportDir: URL = {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let u = base.appendingPathComponent("TVFotos")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}()

private let logQueue = DispatchQueue(label: "dk.fo-to.tvfotos.log")
private let logStamp = ISO8601DateFormatter()
private let logLimit = 1_000_000

/// Adds a line to ~/Library/Logs/TVFotos.log. The log is kept to about a megabyte, plus
/// the megabyte before it in TVFotos.old.log.
func appLog(_ s: String) {
    let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    let url = logs.appendingPathComponent("TVFotos.log")
    let line = "\(logStamp.string(from: Date())) \(s)\n"
    logQueue.sync {
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > logLimit {
            let old = logs.appendingPathComponent("TVFotos.old.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

func L(_ key: String, _ args: CVarArg...) -> String {
    let format = NSLocalizedString(key, comment: "")
    return args.isEmpty ? format : String(format: format, arguments: args)
}

enum Order: String, Codable, CaseIterable { case random, sequential }
enum Quality: String, Codable, CaseIterable { case uhdHEVC, fhdH264 }

struct FolderRef: Codable, Hashable {
    var path: String
    var bookmark: Data?

    /// Resolving the bookmark mounts a network volume (e.g. the NAS) after a reboot.
    func resolve() -> URL {
        if let b = bookmark {
            var stale = false
            if let u = try? URL(resolvingBookmarkData: b, options: [], relativeTo: nil,
                                bookmarkDataIsStale: &stale) {
                return u
            }
        }
        return URL(fileURLWithPath: path)
    }

    static func from(_ url: URL) -> FolderRef {
        FolderRef(path: url.path, bookmark: try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil,
                                                                  relativeTo: nil))
    }
}

struct Settings: Codable, Equatable {
    var folders: [FolderRef] = []
    var includeSubfolders = true
    var perGroup = 15                 // 0 = all photos of the folder
    var folderOrder = Order.random
    var photoOrder = Order.random
    var secondsPerPhoto = 5.0
    var fade = 1.6
    var quality = Quality.uhdHEVC
    // Optional in the file so settings saved before transition styles existed still load.
    private var transitionStyle: TransitionStyle?
    var transition: TransitionStyle {
        get { transitionStyle ?? .dissolve }
        set { transitionStyle = newValue }
    }
    var deviceID: String?
    // Optional in the file so older settings still load.
    private var remoteControl: Bool?
    /// The control page for an iPad or phone on the local network.
    var remote: Bool {
        get { remoteControl ?? false }
        set { remoteControl = newValue }
    }
    // Optional in the file so settings saved before filters existed still load.
    private var photoFilter: PhotoFilter?
    private var hiddenTagKeys: Set<String>?
    var filter: PhotoFilter {
        get { photoFilter ?? PhotoFilter() }
        set { photoFilter = newValue }
    }
    /// Tags left out of the tag list, such as technical ones. They only tidy the list.
    var hiddenTags: Set<String> {
        get { hiddenTagKeys ?? [] }
        set { hiddenTagKeys = newValue }
    }
    /// The folder with moving-photo clips (see Live.swift); nil = photos stay still.
    var liveFolder: FolderRef?

    static let url = supportDir.appendingPathComponent("settings.json")

    static func load() -> Settings {
        if let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(Settings.self, from: d) {
            return s
        }
        return Settings()
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: Settings.url, options: .atomic)
    }

    var period: Double { max(2, secondsPerPhoto) }
    var fadeSeconds: Double { min(max(0.3, fade), period - 1) }
}

/// Sort key that puts "photo-2" before "photo-10".
func naturalLess(_ a: String, _ b: String) -> Bool {
    a.compare(b, options: [.numeric, .caseInsensitive]) == .orderedAscending
}

final class PhotoLibrary {
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "heic", "png", "tif", "tiff"]
    static let skipDirs: Set<String> = ["#recycle", "@eaDir", "Apple TV Photo Cache", "temp"]
    static let minDiscovered = 3

    let settings: Settings
    private(set) var folders: [String: [String]] = [:]
    private var shown: [String: [String]]
    private var folderPos: Int
    private var lastFolder: String?
    private let shownURL = supportDir.appendingPathComponent("shown.json")

    init(settings: Settings) {
        self.settings = settings
        let raw = (try? JSONSerialization.jsonObject(with: Data(contentsOf: shownURL))) as? [String: Any] ?? [:]
        shown = raw.compactMapValues { $0 as? [String] }
        folderPos = raw["_folder_pos"] as? Int ?? -1
    }

    static func forgetShown() {
        try? FileManager.default.removeItem(at: supportDir.appendingPathComponent("shown.json"))
    }

    /// Scans the chosen folders. Slow on a NAS, so callers run it off the main thread.
    func scan() {
        var found = Self.list(settings)
        let filter = settings.filter
        if filter.isActive {
            let entries = PhotoIndex.shared.snapshot.entries
            for (folder, names) in found {
                let kept = names.filter { entries["\(folder)/\($0)"].map(filter.matches) ?? false }
                found[folder] = kept.isEmpty ? nil : kept
            }
        }
        folders = found
    }

    /// Size and change time of a file, which tell whether it has to be read again.
    struct Stamp: Equatable {
        var mtime: Double   // whole seconds since 1970
        var size: Int64
    }

    /// The photos of the chosen folders, before any filter.
    static func list(_ settings: Settings) -> [String: [String]] {
        listWithStamps(settings).folders
    }

    /// The same, with the stamp of every photo by its full path. A folder is asked once
    /// for its names, sizes and times together, which on a network share is far quicker
    /// than asking about every file.
    static func listWithStamps(_ settings: Settings) -> (folders: [String: [String]], stamps: [String: Stamp]) {
        var found: [String: [String]] = [:]
        var stamps: [String: Stamp] = [:]
        for ref in settings.folders {
            walk(ref.resolve(), picked: true, deep: settings.includeSubfolders, into: &found, &stamps)
        }
        return (found, stamps)
    }

    private static let listKeys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey, .contentModificationDateKey, .fileSizeKey]

    private static func walk(_ dir: URL, picked: Bool, deep: Bool, into found: inout [String: [String]],
                             _ stamps: inout [String: Stamp]) {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: listKeys)) ?? []
        let keys = Set(listKeys)
        var photos: [(name: String, stamp: Stamp?)] = []
        var subs: [URL] = []
        for item in items {
            let name = item.lastPathComponent
            let v = try? item.resourceValues(forKeys: keys)
            if v?.isDirectory == true {
                if v?.isHidden != true && !Self.skipDirs.contains(name) { subs.append(item) }
            } else if !name.hasPrefix("."), Self.photoExtensions.contains((name as NSString).pathExtension.lowercased()) {
                var stamp: Stamp?
                if let date = v?.contentModificationDate, let size = v?.fileSize {
                    stamp = Stamp(mtime: date.timeIntervalSince1970.rounded(.down), size: Int64(size))
                }
                photos.append((name, stamp))
            }
        }
        // A folder the user picked counts even with one photo; discovered ones need a few.
        if !photos.isEmpty && (picked || photos.count >= Self.minDiscovered) {
            let folder = dir.path
            found[folder] = photos.map(\.name).sorted(by: naturalLess)
            for p in photos { stamps["\(folder)/\(p.name)"] = p.stamp }
        }
        guard deep else { return }
        for s in subs.sorted(by: { naturalLess($0.lastPathComponent, $1.lastPathComponent) }) {
            walk(s, picked: false, deep: true, into: &found, &stamps)
        }
    }

    /// The next group of photos to show (full paths), and its folder.
    func nextGroup() -> (folder: String, photos: [URL])? {
        guard !folders.isEmpty else { return nil }
        let folder: String
        if settings.folderOrder == .sequential {
            let order = folders.keys.sorted(by: naturalLess)
            folderPos = (folderPos + 1) % order.count
            folder = order[folderPos]
        } else {
            let choices = folders.keys.filter { $0 != lastFolder }
            folder = (choices.isEmpty ? Array(folders.keys) : choices).randomElement()!
        }
        lastFolder = folder
        let all = folders[folder]!
        let seen = Set(shown[folder] ?? [])
        var fresh = all.filter { !seen.contains($0) }
        if fresh.isEmpty {  // everything here was shown already: start these photos over
            let current = Set(all)
            shown[folder]?.removeAll { current.contains($0) }
            fresh = all
        }
        let n = settings.perGroup <= 0 ? fresh.count : min(settings.perGroup, fresh.count)
        let picked = settings.photoOrder == .sequential
            ? Array(fresh.prefix(n))
            : Array(fresh.shuffled().prefix(n)).sorted(by: naturalLess)
        shown[folder, default: []].append(contentsOf: picked)
        saveShown()
        return (folder, picked.map { URL(fileURLWithPath: folder).appendingPathComponent($0) })
    }

    private func saveShown() {
        var raw: [String: Any] = shown
        raw["_folder_pos"] = folderPos
        if let d = try? JSONSerialization.data(withJSONObject: raw) {
            try? d.write(to: shownURL, options: .atomic)
        }
    }
}
