// Settings, the photo library scan and the choice of which photos to show next.
import Foundation

let supportDir: URL = {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let u = base.appendingPathComponent("TVFotos")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}()

func appLog(_ s: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TVFotos.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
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
    var deviceID: String?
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

    /// The photos of the chosen folders, before any filter.
    static func list(_ settings: Settings) -> [String: [String]] {
        var found: [String: [String]] = [:]
        for ref in settings.folders {
            let root = ref.resolve()
            if settings.includeSubfolders {
                walk(root, root: root, into: &found)
            } else {
                let names = photos(in: root)
                if !names.isEmpty { found[root.path] = names }
            }
        }
        return found
    }

    private static func photos(in dir: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && Self.photoExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted(by: naturalLess)
    }

    private static func walk(_ dir: URL, root: URL, into found: inout [String: [String]]) {
        let names = photos(in: dir)
        // A folder the user picked counts even with one photo; discovered ones need a few.
        if !names.isEmpty && (dir == root || names.count >= Self.minDiscovered) {
            found[dir.path] = names
        }
        let subs = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                                   options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .filter { !Self.skipDirs.contains($0.lastPathComponent) }
            .sorted { naturalLess($0.lastPathComponent, $1.lastPathComponent) }
        for s in subs { walk(s, root: root, into: &found) }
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
