// Filtering a show by what is stored in the photos: capture date, tags, rating and colour label.
// Reading that from a network folder is slow, so it happens once, in the background, and is remembered.
import Foundation
import ImageIO

struct PhotoMeta: Codable, Equatable {
    var mtime: Double
    var size: Int64
    var date: String?       // "yyyy-MM-dd", as the camera recorded it
    var tags: [String]?
    var rating: Int?        // 1...5
    var label: String?

    var year: Int? { date.flatMap { Int($0.prefix(4)) } }
    var month: Int? { date.flatMap { Int($0.dropFirst(5).prefix(2)) } }
}

enum Season: String, Codable, CaseIterable {
    case winter, spring, summer, autumn

    init?(month: Int) {
        switch month {
        case 12, 1, 2: self = .winter
        case 3...5: self = .spring
        case 6...8: self = .summer
        case 9...11: self = .autumn
        default: return nil
        }
    }
}

/// Tags and labels are compared without regard to case or surrounding spaces.
func filterKey(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

/// Different kinds of criteria must all match; within a kind any choice is enough
/// (for tags, `allTags` asks for every chosen one instead).
struct PhotoFilter: Codable, Equatable {
    var enabled = false
    var from: String?       // "yyyy-MM-dd", inclusive
    var to: String?
    var years: Set<Int> = []
    var seasons: Set<Season> = []
    var tags: Set<String> = []      // keys from filterKey
    var allTags = false
    var minRating = 0
    var labels: Set<String> = []    // keys from filterKey

    var hasCriteria: Bool {
        from != nil || to != nil || !years.isEmpty || !seasons.isEmpty || !tags.isEmpty || minRating > 0 || !labels.isEmpty
    }
    var isActive: Bool { enabled && hasCriteria }

    func matches(_ m: PhotoMeta) -> Bool {
        if from != nil || to != nil {
            guard let d = m.date else { return false }
            if let from, d < from { return false }
            if let to, d > to { return false }
        }
        if !years.isEmpty {
            guard let y = m.year, years.contains(y) else { return false }
        }
        if !seasons.isEmpty {
            guard let mo = m.month, let s = Season(month: mo), seasons.contains(s) else { return false }
        }
        if !tags.isEmpty {
            let have = Set((m.tags ?? []).map(filterKey))
            if allTags ? !tags.isSubset(of: have) : tags.isDisjoint(with: have) { return false }
        }
        if minRating > 0, (m.rating ?? 0) < minRating { return false }
        if !labels.isEmpty {
            guard let l = m.label, labels.contains(filterKey(l)) else { return false }
        }
        return true
    }
}

/// What the photos of the chosen folders offer to filter on, and how many match now.
struct PhotoFacets: Equatable {
    struct Item: Identifiable, Equatable {
        let key: String
        let name: String
        let count: Int
        var id: String { key }
    }
    var indexed = 0
    var matching = 0
    var withoutDate = 0
    var firstDate: String?
    var lastDate: String?
    var years: [(year: Int, count: Int)] = []
    var tags: [Item] = []
    var labels: [Item] = []

    static func == (a: PhotoFacets, b: PhotoFacets) -> Bool {
        a.indexed == b.indexed && a.matching == b.matching && a.withoutDate == b.withoutDate
            && a.firstDate == b.firstDate && a.lastDate == b.lastDate
            && a.years.map(\.year) == b.years.map(\.year) && a.years.map(\.count) == b.years.map(\.count)
            && a.tags == b.tags && a.labels == b.labels
    }

    init() {}

    init(files: [String], entries: [String: PhotoMeta], filter: PhotoFilter) {
        var years: [Int: Int] = [:]
        var tags: [String: (names: [String: Int], count: Int)] = [:]
        var labels: [String: (names: [String: Int], count: Int)] = [:]
        for path in files {
            guard let m = entries[path] else { continue }
            indexed += 1
            if filter.matches(m) { matching += 1 }
            if let d = m.date {
                if let y = m.year { years[y, default: 0] += 1 }
                if firstDate == nil || d < firstDate! { firstDate = d }
                if lastDate == nil || d > lastDate! { lastDate = d }
            } else {
                withoutDate += 1
            }
            for t in Set(m.tags ?? []) {
                let k = filterKey(t)
                tags[k, default: ([:], 0)].names[t, default: 0] += 1
                tags[k]!.count += 1
            }
            if let l = m.label {
                let k = filterKey(l)
                labels[k, default: ([:], 0)].names[l, default: 0] += 1
                labels[k]!.count += 1
            }
        }
        // Shown under the spelling used most often.
        func items(_ d: [String: (names: [String: Int], count: Int)]) -> [Item] {
            d.map { k, v in
                let name = v.names.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? k
                return Item(key: k, name: name, count: v.count)
            }
            .sorted { $0.count != $1.count ? $0.count > $1.count : naturalLess($0.name, $1.name) }
        }
        self.years = years.sorted { $0.key > $1.key }.map { (year: $0.key, count: $0.value) }
        self.tags = items(tags)
        self.labels = items(labels)
    }
}

final class PhotoIndex {
    static let shared = PhotoIndex()

    struct Progress: Equatable {
        var running = false
        var done = 0
        var total = 0
        var unreadable = 0
        var reading = 0     // photos whose data had to be read, not just checked
    }

    /// Called from the indexing thread now and then, and when a run ends.
    var onChange: (() -> Void)?

    private let url = supportDir.appendingPathComponent("photo-index.json")
    private let lock = NSLock()
    private var entries: [String: PhotoMeta]
    private var files: [String] = []
    private var progressValue = Progress()
    private var runID = 0
    private var unsaved = false

    private init() {
        entries = (try? JSONDecoder().decode([String: PhotoMeta].self, from: Data(contentsOf: url))) ?? [:]
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var snapshot: (entries: [String: PhotoMeta], files: [String]) { locked { (entries, files) } }
    var progress: Progress { locked { progressValue } }

    /// Brings the index up to date in the background; a newer call replaces a run in progress.
    func update(_ settings: Settings) {
        Thread.detachNewThread { [self] in
            Thread.current.qualityOfService = .utility
            run(settings)
        }
    }

    /// Stops a run in progress. What has been read so far stays.
    func cancel() {
        locked {
            runID += 1
            progressValue.running = false
        }
        save()
    }

    /// One file at a time, on purpose: a NAS copes badly with many parallel reads.
    func run(_ settings: Settings) {
        let id: Int = locked {
            runID += 1
            progressValue = Progress(running: true)
            // Listing a NAS takes a while: offer what is already known until then.
            if files.isEmpty {
                let roots = settings.folders.map { $0.path + "/" }
                files = entries.keys.filter { path in roots.contains { path.hasPrefix($0) } }
            }
            return runID
        }
        let started = Date()
        onChange?()
        let (listing, stamps) = PhotoLibrary.listWithStamps(settings)
        let paths = listing.flatMap { folder, names in names.map { "\(folder)/\($0)" } }.sorted(by: naturalLess)
        let stillCurrent: Bool = locked {
            guard id == runID else { return false }
            files = paths
            progressValue.total = paths.count
            return true
        }
        guard stillCurrent else { return }
        onChange?()

        var lastNote = Date(), lastSave = Date()
        for (i, path) in paths.enumerated() {
            if locked({ id != runID }) { return }
            autoreleasepool {
                // The listing brought size and time along; ask about the file itself only
                // if it did not.
                let mtime: Double, size: Int64
                if let stamp = stamps[path] {
                    (mtime, size) = (stamp.mtime, stamp.size)
                } else {
                    var st = stat()
                    guard stat(path, &st) == 0 else {
                        locked { progressValue.unreadable += 1 }
                        return
                    }
                    (mtime, size) = (Double(st.st_mtimespec.tv_sec), Int64(st.st_size))
                }
                let known = locked { entries[path] }
                if known?.mtime == mtime, known?.size == size { return }
                let meta = Self.read(path, mtime: mtime, size: size)
                locked {
                    entries[path] = meta
                    unsaved = true
                    progressValue.reading += 1
                }
            }
            locked { progressValue.done = i + 1 }
            if Date().timeIntervalSince(lastNote) > 1 {
                lastNote = Date()
                onChange?()
            }
            if Date().timeIntervalSince(lastSave) > 30 {
                lastSave = Date()
                save()
            }
        }
        removeDeleted(roots: settings.folders.map { $0.resolve().path }, current: Set(paths))
        save()
        locked {
            if id == runID { progressValue.running = false }
        }
        appLog("photo index: \(paths.count) photos, \(locked { progressValue.reading }) read, \(Int(Date().timeIntervalSince(started))) s")
        onChange?()
    }

    func save() {
        let data: Data? = locked {
            guard unsaved else { return nil }
            unsaved = false
            return try? JSONEncoder().encode(entries)
        }
        try? data?.write(to: url, options: .atomic)
    }

    /// Forgets photos that are gone, but never because a folder is simply not connected right now.
    private func removeDeleted(roots: [String], current: Set<String>) {
        let reachable = roots.filter { FileManager.default.fileExists(atPath: $0) }
        let candidates = locked { entries.keys.filter { !current.contains($0) } }
        for path in candidates where reachable.contains(where: { path.hasPrefix($0 + "/") }) {
            if !FileManager.default.fileExists(atPath: path) {
                locked {
                    entries[path] = nil
                    unsaved = true
                }
            }
        }
    }

    // MARK: Reading one photo

    static func read(_ path: String, mtime: Double, size: Int64) -> PhotoMeta {
        var meta = PhotoMeta(mtime: mtime, size: size)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, options) else { return meta }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, options) as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        let xmp = CGImageSourceCopyMetadataAtIndex(src, 0, nil)

        // TIFF DateTime is left out: it says when the file was edited, not when the photo was taken.
        let dates: [String?] = [
            exif?[kCGImagePropertyExifDateTimeOriginal] as? String,
            xmp.flatMap { xmpString($0, "photoshop:DateCreated") },
            xmp.flatMap { xmpString($0, "exif:DateTimeOriginal") },
            exif?[kCGImagePropertyExifDateTimeDigitized] as? String,
        ]
        meta.date = dates.lazy.compactMap { $0.flatMap(normalizedDate) }.first

        var tags: [String] = []
        if let k = iptc?[kCGImagePropertyIPTCKeywords] as? [String] { tags += k }
        if let k = iptc?[kCGImagePropertyIPTCKeywords] as? String { tags.append(k) }
        if let xmp, let tag = CGImageMetadataCopyTagWithPath(xmp, nil, "dc:subject" as CFString) {
            tags += strings(CGImageMetadataTagCopyValue(tag))
        }
        var seen = Set<String>()
        let unique = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(filterKey($0)).inserted }
        meta.tags = unique.isEmpty ? nil : unique

        let rating = xmp.flatMap { xmpString($0, "xmp:Rating") }.flatMap { Double($0) }.map { Int($0) }
            ?? (iptc?[kCGImagePropertyIPTCStarRating] as? Int)
        if let rating, (1...5).contains(rating) { meta.rating = rating }

        if let label = xmp.flatMap({ xmpString($0, "xmp:Label") })?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty {
            meta.label = label
        }
        return meta
    }

    private static func xmpString(_ xmp: CGImageMetadata, _ path: String) -> String? {
        CGImageMetadataCopyStringValueWithPath(xmp, nil, path as CFString) as String?
    }

    private static func strings(_ value: CFTypeRef?) -> [String] {
        guard let value else { return [] }
        if let s = value as? String { return [s] }
        if CFGetTypeID(value) == CGImageMetadataTagGetTypeID() {
            return strings(CGImageMetadataTagCopyValue(value as! CGImageMetadataTag))
        }
        if let a = value as? [AnyObject] { return a.flatMap { strings($0) } }
        return []
    }

    /// "2019:06:09 15:02:11" or "2019-06-09T15:02:11" becomes "2019-06-09". Lightroom uses 1904 for "no date".
    static func normalizedDate(_ raw: String) -> String? {
        let parts = raw.prefix(10).split(whereSeparator: { $0 == ":" || $0 == "-" }).map(String.init)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              y > 1904, (1...12).contains(m), (1...31).contains(d) else { return nil }
        return parts.joined(separator: "-")
    }
}
