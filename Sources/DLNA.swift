// Finding DLNA TVs (SSDP) and controlling their media renderer (UPnP AVTransport).
import Darwin
import Foundation

struct DLNARenderer: Hashable {
    let name: String
    let model: String
    let host: String
    let controlURL: URL
}

enum SSDP {
    /// Sends M-SEARCH for media renderers and collects the answers for `timeout` seconds.
    static func discover(timeout: Double = 3) -> [DLNARenderer] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(1900).bigEndian
        addr.sin_addr.s_addr = inet_addr("239.255.255.250")
        let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\n" +
                  "ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n"
        for _ in 0..<2 {
            _ = msg.withCString { p in
                withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, p, strlen(p), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        var locations = Set<String>()
        let end = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 4096)
        while Date() < end {
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0, let text = String(bytes: buf[0..<n], encoding: .utf8) else { continue }
            for line in text.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("location:") {
                locations.insert(line.dropFirst(9).trimmingCharacters(in: .whitespaces))
            }
        }
        // Fetch each device description for its name and AVTransport control URL.
        var found: [DLNARenderer] = []
        let group = DispatchGroup()
        let lock = NSLock()
        for loc in locations {
            guard let url = URL(string: loc) else { continue }
            group.enter()
            // Off URLSession's delegate queue: protocolSink waits for a second request.
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                guard let data = fetch(URLRequest(url: url, timeoutInterval: 4)),
                      let xml = String(data: data, encoding: .utf8),
                      let (r, cm) = parse(xml, base: url) else { return }
                // Skip audio-only renderers such as AV receivers and speakers.
                if let cm, let sink = protocolSink(cm), !sink.contains("video/") { return }
                lock.lock(); found.append(r); lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + 5)
        return found.sorted { $0.name < $1.name }
    }

    static func tag(_ name: String, in s: Substring) -> String? {
        guard let a = s.range(of: "<\(name)>"), let b = s.range(of: "</\(name)>", range: a.upperBound..<s.endIndex)
        else { return nil }
        return String(s[a.upperBound..<b.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The renderer and its ConnectionManager control URL, if any.
    static func parse(_ xml: String, base: URL) -> (DLNARenderer, URL?)? {
        let all = Substring(xml)
        // Find the AVTransport service and the ConnectionManager next to it.
        var control: String?
        var managers: [String] = []
        var rest = all
        while let a = rest.range(of: "<service>"), let b = rest.range(of: "</service>", range: a.upperBound..<rest.endIndex) {
            let block = rest[a.upperBound..<b.lowerBound]
            let type = tag("serviceType", in: block) ?? ""
            if type.contains("AVTransport") { control = tag("controlURL", in: block) }
            if type.contains("ConnectionManager"), let c = tag("controlURL", in: block) { managers.append(c) }
            rest = rest[b.upperBound...]
        }
        guard let control, let controlURL = URL(string: control, relativeTo: base)?.absoluteURL else { return nil }
        let dir = control.split(separator: "/").dropLast().joined(separator: "/")
        let cm = (managers.first { $0.split(separator: "/").dropLast().joined(separator: "/") == dir } ?? managers.first)
            .flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
        let name = tag("friendlyName", in: all) ?? base.host ?? "TV"
        let model = [tag("manufacturer", in: all), tag("modelNumber", in: all) ?? tag("modelName", in: all)]
            .compactMap { $0 }.joined(separator: " ")
        return (DLNARenderer(name: name, model: model, host: base.host ?? "", controlURL: controlURL), cm)
    }

    /// The formats a renderer accepts (GetProtocolInfo Sink), or nil when it does not answer.
    static func protocolSink(_ url: URL) -> String? {
        let cm = "urn:schemas-upnp-org:service:ConnectionManager:1"
        var req = URLRequest(url: url, timeoutInterval: 4)
        req.httpMethod = "POST"
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\
        <u:GetProtocolInfo xmlns:u="\(cm)"></u:GetProtocolInfo></s:Body></s:Envelope>
        """.utf8)
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(cm)#GetProtocolInfo\"", forHTTPHeaderField: "SOAPACTION")
        guard let data = fetch(req), let body = String(data: data, encoding: .utf8) else { return nil }
        return tag("Sink", in: Substring(body)) ?? ""
    }

    /// Blocking HTTP request; the body of a 200 answer, else nil. Never call on URLSession's queue.
    static func fetch(_ req: URLRequest) -> Data? {
        var out: Data?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if (resp as? HTTPURLResponse)?.statusCode == 200 { out = data }
            done.signal()
        }.resume()
        done.wait()
        return out
    }
}

/// Plays the stream on a renderer and watches it. The TV's own remote is in charge: Stop
/// (or switching the TV off or to another input) ends the show, and Pause is left alone.
final class DLNAController {
    enum End { case stoppedOnTV, unreachable }

    let renderer: DLNARenderer
    private let avt = "urn:schemas-upnp-org:service:AVTransport:1"
    private var timer: DispatchSourceTimer?
    private var restarts = 0
    private var played = false
    private var silent = 0
    private var ended = false
    private var streamURL: URL?
    var onLog: ((String) -> Void)?
    /// Called once, from a background queue, when the TV ended the show.
    var onEnd: ((End) -> Void)?

    init(renderer: DLNARenderer) { self.renderer = renderer }

    @discardableResult
    func soap(_ action: String, _ args: String = "") -> (ok: Bool, body: String) {
        let body = """
        <?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" \
        s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="\(avt)">\
        <InstanceID>0</InstanceID>\(args)</u:\(action)></s:Body></s:Envelope>
        """
        var req = URLRequest(url: renderer.controlURL, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.httpBody = body.data(using: .utf8)
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(avt)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        var result = (false, "")
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            result = (code == 200, data.flatMap { String(data: $0, encoding: .utf8) } ?? "")
            done.signal()
        }.resume()
        done.wait()
        return result
    }

    /// The transport state, such as PLAYING or STOPPED; nil if the TV does not answer.
    func state() -> String? {
        let r = soap("GetTransportInfo")
        guard r.ok else { return nil }
        return SSDP.tag("CurrentTransportState", in: Substring(r.body)) ?? "?"
    }

    func play(_ url: URL, title: String) -> Bool {
        streamURL = url
        let esc = { (s: String) in
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        // The TV only accepts MPEG-TS announced as video/mpeg.
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" \
        xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="1" parentID="0" restricted="1">\
        <dc:title>\(esc(title))</dc:title><upnp:class>object.item.videoItem</upnp:class>\
        <res protocolInfo="http-get:*:video/mpeg:*">\(esc(url.absoluteString))</res></item></DIDL-Lite>
        """
        soap("Stop")
        let set = soap("SetAVTransportURI", "<CurrentURI>\(esc(url.absoluteString))</CurrentURI>" +
                                            "<CurrentURIMetaData>\(esc(didl))</CurrentURIMetaData>")
        guard set.ok else { onLog?("SetAVTransportURI failed: \(set.body.prefix(300))"); return false }
        return soap("Play", "<Speed>1</Speed>").ok
    }

    /// Every 5 s. Once the TV has played, a stop means someone stopped it (the remote, the
    /// TV switched off or to another input): the show ends instead of starting again.
    /// Before that, a TV that did not start is asked again, at most 3 times.
    /// No answer for about a minute (the TV is off) also ends the show.
    func startWatchdog(title: String) {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self, !self.ended, let url = self.streamURL else { return }
            guard let s = self.state() else {
                self.silent += 1
                if self.silent >= 6 { self.end(.unreachable, "no answer") }
                return
            }
            self.silent = 0
            switch s {
            case "PLAYING", "PAUSED_PLAYBACK":
                self.played = true
            case "STOPPED", "NO_MEDIA_PRESENT":
                if self.played {
                    self.end(.stoppedOnTV, s)
                } else if self.restarts < 3 {
                    self.restarts += 1
                    self.onLog?("\(s) before playing -> play again")
                    _ = self.play(url, title: title)
                } else {
                    self.end(.stoppedOnTV, "\(s), did not start")
                }
            default:
                break   // TRANSITIONING and the like: wait
            }
        }
        t.resume()
        timer = t
    }

    private func end(_ why: End, _ detail: String) {
        ended = true
        timer?.cancel()
        onLog?("TV ended the show: \(detail)")
        onEnd?(why)
    }

    /// Stops watching, and stops the TV unless it already ended the show by itself (a TV in
    /// standby is not to be woken by a command).
    func stop() {
        timer?.cancel()
        timer = nil
        if !ended { soap("Stop") }
    }
}

/// This Mac's address on the interface that reaches `host`.
func localAddress(toward host: String) -> String? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var dst = sockaddr_in()
    dst.sin_family = sa_family_t(AF_INET)
    dst.sin_port = in_port_t(9).bigEndian
    dst.sin_addr.s_addr = inet_addr(host)
    let ok = withUnsafePointer(to: &dst) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard ok == 0 else { return nil }
    var me = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &me) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    return String(cString: inet_ntoa(me.sin_addr))
}
