// Finding AirPlay video receivers and Chromecasts on the network (Bonjour).
import Foundation
import Network

struct BonjourDevice: Hashable {
    let name: String
    let model: String
    let endpoint: NWEndpoint
}

enum Bonjour {
    /// Browses `type` for `timeout` seconds and returns what was seen, with TXT records.
    static func browse(_ type: String, timeout: Double = 2.5) -> [(NWEndpoint, [String: String])] {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: .tcp)
        var results: [(NWEndpoint, [String: String])] = []
        let lock = NSLock()
        browser.browseResultsChangedHandler = { set, _ in
            lock.lock()
            results = set.map { r in
                var txt: [String: String] = [:]
                if case .bonjour(let record) = r.metadata { txt = record.dictionary }
                return (r.endpoint, txt)
            }
            lock.unlock()
        }
        browser.start(queue: .global(qos: .userInitiated))
        Thread.sleep(forTimeInterval: timeout)
        browser.cancel()
        lock.lock(); defer { lock.unlock() }
        return results
    }

    static func serviceName(_ e: NWEndpoint) -> String {
        if case .service(let name, _, _, _) = e { return name }
        return "\(e)"
    }

    /// AirPlay receivers that can show video (Apple TV, AirPlay 2 TVs), not speakers or this Mac.
    static func airplayVideo() -> [BonjourDevice] {
        let me = Host.current().localizedName ?? ""
        return browse("_airplay._tcp").compactMap { e, txt in
            let name = serviceName(e)
            // Feature bit 0 means the receiver supports video.
            let features = txt["features"]?.split(separator: ",").first.flatMap { UInt64($0.dropFirst(2), radix: 16) } ?? 0
            guard features & 1 == 1, name != me else { return nil }
            return BonjourDevice(name: name, model: txt["model"] ?? "AirPlay", endpoint: e)
        }.sorted { $0.name < $1.name }
    }

    static func chromecasts() -> [BonjourDevice] {
        browse("_googlecast._tcp").map { e, txt in
            BonjourDevice(name: txt["fn"] ?? serviceName(e), model: txt["md"] ?? "Chromecast", endpoint: e)
        }.sorted { $0.name < $1.name }
    }
}
