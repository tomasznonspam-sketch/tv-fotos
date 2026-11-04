// Minimal Google Cast (CASTV2) sender: launches the Default Media Receiver on a Chromecast
// or Google TV and asks it to play the live HLS stream.
import Foundation
import Network

final class CastClient {
    private let endpoint: NWEndpoint
    private var conn: NWConnection?
    private let q = DispatchQueue(label: "cast")
    private var heartbeat: DispatchSourceTimer?
    private var buffer = Data()
    private var transportID: String?
    private var sessionID: String?
    private var mediaURL: URL?
    private var title = ""
    private var requestID = 1
    var onLog: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    static let nsConnection = "urn:x-cast:com.google.cast.tp.connection"
    static let nsHeartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    static let nsReceiver = "urn:x-cast:com.google.cast.receiver"
    static let nsMedia = "urn:x-cast:com.google.cast.media"
    static let defaultMediaReceiver = "CC1AD845"

    init(endpoint: NWEndpoint) { self.endpoint = endpoint }

    func play(_ url: URL, title: String) {
        mediaURL = url
        self.title = title
        let tls = NWProtocolTLS.Options()
        // Cast devices use self-signed certificates.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, done in done(true) }, q)
        let c = NWConnection(to: endpoint, using: NWParameters(tls: tls, tcp: .init()))
        c.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.onLog?("cast connected")
                self.send(Self.nsConnection, to: "receiver-0", ["type": "CONNECT"])
                self.send(Self.nsReceiver, to: "receiver-0", ["type": "LAUNCH", "appId": Self.defaultMediaReceiver,
                                                              "requestId": self.nextID()])
                self.startHeartbeat()
            case .failed(let e):
                self.onFailure?("\(e)")
            default: break
            }
        }
        conn = c
        c.start(queue: q)
        receive()
    }

    func stop() {
        q.async { [self] in
            if let s = sessionID { send(Self.nsReceiver, to: "receiver-0", ["type": "STOP", "sessionId": s, "requestId": nextID()]) }
            heartbeat?.cancel()
            q.asyncAfter(deadline: .now() + 0.5) { self.conn?.cancel() }
        }
    }

    private func nextID() -> Int { requestID += 1; return requestID }

    private func startHeartbeat() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in self?.send(Self.nsHeartbeat, to: "receiver-0", ["type": "PING"]) }
        t.resume()
        heartbeat = t
    }

    private func handle(namespace: String, source: String, payload: String) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "PING":
            send(Self.nsHeartbeat, to: source, ["type": "PONG"])
        case "RECEIVER_STATUS":
            let apps = ((obj["status"] as? [String: Any])?["applications"] as? [[String: Any]]) ?? []
            guard transportID == nil,
                  let app = apps.first(where: { $0["appId"] as? String == Self.defaultMediaReceiver }),
                  let tid = app["transportId"] as? String, let url = mediaURL else { return }
            transportID = tid
            sessionID = app["sessionId"] as? String
            send(Self.nsConnection, to: tid, ["type": "CONNECT"])
            send(Self.nsMedia, to: tid, [
                "type": "LOAD", "requestId": nextID(), "autoplay": true,
                "media": [
                    "contentId": url.absoluteString, "contentUrl": url.absoluteString,
                    "contentType": "application/x-mpegURL", "streamType": "LIVE",
                    "hlsSegmentFormat": "ts", "hlsVideoSegmentFormat": "mpeg2_ts",
                    "metadata": ["metadataType": 0, "title": title],
                ] as [String: Any],
            ])
            onLog?("cast LOAD sent")
        case "LOAD_FAILED", "LAUNCH_ERROR", "INVALID_REQUEST":
            onFailure?(type)
        case "MEDIA_STATUS":
            if let st = (obj["status"] as? [[String: Any]])?.first?["playerState"] as? String { onLog?("cast state \(st)") }
        default: break
        }
    }

    // MARK: framing: 4-byte big-endian length + CastMessage protobuf

    private func send(_ ns: String, to dest: String, _ payload: [String: Any]) {
        guard let json = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: json, encoding: .utf8) else { return }
        var m = Data()
        m.append(varintField(1, 0))                 // protocol_version CASTV2_1_0
        m.append(stringField(2, "sender-0"))        // source_id
        m.append(stringField(3, dest))              // destination_id
        m.append(stringField(4, ns))                // namespace
        m.append(varintField(5, 0))                 // payload_type STRING
        m.append(stringField(6, text))              // payload_utf8
        var frame = Data([UInt8(m.count >> 24 & 0xFF), UInt8(m.count >> 16 & 0xFF),
                          UInt8(m.count >> 8 & 0xFF), UInt8(m.count & 0xFF)])
        frame.append(m)
        conn?.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func receive() {
        conn?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data { self.buffer.append(data); self.drain() }
            if !done && err == nil { self.receive() }
        }
    }

    private func drain() {
        while buffer.count >= 4 {
            let b = [UInt8](buffer.prefix(4))
            let n = Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
            guard buffer.count >= 4 + n else { return }
            let msg = [UInt8](buffer.dropFirst(4).prefix(n))
            buffer = Data(buffer.dropFirst(4 + n))
            var fields: [Int: String] = [:]
            var i = 0
            while i < msg.count {
                let (key, k1) = varint(msg, i); i = k1
                let field = Int(key >> 3), wire = key & 7
                if wire == 0 { (_, i) = varint(msg, i) }
                else if wire == 2 {
                    let (len, k2) = varint(msg, i); i = k2
                    let end = min(msg.count, i + Int(len))
                    fields[field] = String(bytes: msg[i..<end], encoding: .utf8)
                    i = end
                } else { break }
            }
            if let ns = fields[4], let payload = fields[6] {
                handle(namespace: ns, source: fields[2] ?? "receiver-0", payload: payload)
            }
        }
    }

    private func varint(_ b: [UInt8], _ start: Int) -> (UInt64, Int) {
        var v: UInt64 = 0, shift: UInt64 = 0, i = start
        while i < b.count {
            v |= UInt64(b[i] & 0x7F) << shift
            i += 1
            if b[i - 1] & 0x80 == 0 { break }
            shift += 7
        }
        return (v, i)
    }

    private func encodeVarint(_ v: UInt64) -> Data {
        var v = v, d = Data()
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            d.append(byte)
        } while v != 0
        return d
    }

    private func varintField(_ field: Int, _ value: UInt64) -> Data {
        encodeVarint(UInt64(field << 3)) + encodeVarint(value)
    }

    private func stringField(_ field: Int, _ s: String) -> Data {
        let bytes = Data(s.utf8)
        return encodeVarint(UInt64(field << 3 | 2)) + encodeVarint(UInt64(bytes.count)) + bytes
    }
}
