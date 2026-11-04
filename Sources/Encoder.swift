// Hardware video encoding (VideoToolbox) of the slideshow frames into an MPEG-TS stream.
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

final class VideoEncoder {
    let width: Int, height: Int, fps: Int
    let hevc: Bool
    private var session: VTCompressionSession?
    private var pool: CVPixelBufferPool?
    private let ci = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    private let rec709 = CGColorSpace(name: CGColorSpace.itur_709)!
    private let inFlight = DispatchSemaphore(value: 6)  // bounds memory held by queued frames
    private var frameIndex: Int64 = 0
    /// Called with each encoded access unit (Annex B), its PTS in 90 kHz units and keyframe flag.
    var onFrame: ((Data, Int64, Bool) -> Void)?

    init(width: Int, height: Int, fps: Int, hevc: Bool, bitrate: Int) throws {
        self.width = width; self.height = height; self.fps = fps; self.hevc = hevc
        var s: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                            codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                            encoderSpecification: spec, imageBufferAttributes: nil,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &s)
        guard st == noErr, let s else { throw NSError(domain: "VideoEncoder", code: Int(st)) }
        session = s
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: false,
            kVTCompressionPropertyKey_AllowFrameReordering: false,   // PTS == DTS keeps the muxer simple
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps,      // a keyframe every second
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_ProfileLevel: hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (k, v) in props { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(s)

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }

    /// Renders a Core Image frame into a new pixel buffer in BT.709 video range.
    func render(_ image: CIImage) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &pb)
        guard let pb else { return nil }
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        ci.render(image, to: pb, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: rec709)
        return pb
    }

    /// Encodes one frame. The same buffer may be passed repeatedly for still frames.
    func encode(_ pb: CVPixelBuffer) {
        guard let session else { return }
        inFlight.wait()
        let pts = CMTime(value: frameIndex, timescale: CMTimeScale(fps))
        let pts90k = frameIndex * Int64(90000 / fps)
        frameIndex += 1
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts,
                                        duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                                        frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            defer { self?.inFlight.signal() }
            guard let self, status == noErr, let sample else { return }
            let (data, key) = self.annexB(sample)
            self.onFrame?(data, pts90k, key)
        }
    }

    func finish() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    /// Converts a length-prefixed sample to an Annex B access unit with an AUD, adding the
    /// parameter sets in front of keyframes so a player can join the stream at any keyframe.
    private func annexB(_ sample: CMSampleBuffer) -> (Data, Bool) {
        let start: [UInt8] = [0, 0, 0, 1]
        var out = Data()
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        out.append(contentsOf: start)
        out.append(contentsOf: hevc ? [0x46, 0x01, 0x50] : [0x09, 0xF0])  // access unit delimiter
        if key, let fmt = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            if hevc {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                                   parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                                   nalUnitHeaderLengthOut: nil)
            } else {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                                   parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                                   nalUnitHeaderLengthOut: nil)
            }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if hevc {
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                       parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                       nalUnitHeaderLengthOut: nil)
                } else {
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                       parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                       nalUnitHeaderLengthOut: nil)
                }
                if let ptr {
                    out.append(contentsOf: start)
                    out.append(ptr, count: size)
                }
            }
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return (out, key) }
        var length = 0
        var base: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &base)
        guard let base else { return (out, key) }
        let bytes = UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self)
        var off = 0
        while off + 4 <= length {
            let n = Int(bytes[off]) << 24 | Int(bytes[off + 1]) << 16 | Int(bytes[off + 2]) << 8 | Int(bytes[off + 3])
            off += 4
            guard n > 0, off + n <= length else { break }
            out.append(contentsOf: start)
            out.append(bytes + off, count: n)
            off += n
        }
        return (out, key)
    }
}

/// Minimal MPEG-TS muxer for one video stream.
final class TSMuxer {
    static let pmtPID: UInt16 = 0x1000, videoPID: UInt16 = 0x0100
    private let streamType: UInt8
    private var cc: [UInt16: UInt8] = [:]
    private var framesSincePSI = 1000
    /// PTS sits this far ahead of the PCR, giving the player time to decode.
    private let ptsDelay: Int64 = 63000

    init(hevc: Bool) { streamType = hevc ? 0x24 : 0x1B }

    func mux(_ au: Data, pts: Int64, key: Bool) -> Data {
        var out = Data()
        if key || framesSincePSI >= 10 {
            out.append(psiPacket(pid: 0, table: pat()))
            out.append(psiPacket(pid: Self.pmtPID, table: pmt()))
            framesSincePSI = 0
        }
        framesSincePSI += 1
        let p = (pts + ptsDelay) & 0x1_FFFF_FFFF
        var pes = Data([0, 0, 1, 0xE0, 0, 0, 0x80, 0x80, 5])
        pes.append(contentsOf: [
            UInt8(0x21 | ((p >> 29) & 0x0E)), UInt8((p >> 22) & 0xFF), UInt8(((p >> 14) & 0xFE) | 1),
            UInt8((p >> 7) & 0xFF), UInt8(((p << 1) & 0xFE) | 1),
        ])
        pes.append(au)
        out.append(packetize(pes, pcr: pts & 0x1_FFFF_FFFF, key: key))
        return out
    }

    private func counter(_ pid: UInt16) -> UInt8 {
        let c = cc[pid, default: 0]
        cc[pid] = (c + 1) & 0x0F
        return c
    }

    private func packetize(_ pes: Data, pcr: Int64, key: Bool) -> Data {
        let pes = [UInt8](pes)
        let pid = Self.videoPID
        var out = Data(capacity: (pes.count / 184 + 2) * 188)
        var off = 0
        var first = true
        while off < pes.count {
            var hasAF = false
            var af: [UInt8] = []   // adaptation field after its length byte
            if first {
                // PCR, plus the random access flag on keyframes.
                hasAF = true
                af = [UInt8(0x10 | (key ? 0x40 : 0)),
                      UInt8((pcr >> 25) & 0xFF), UInt8((pcr >> 17) & 0xFF), UInt8((pcr >> 9) & 0xFF),
                      UInt8((pcr >> 1) & 0xFF), UInt8(((pcr & 1) << 7) | 0x7E), 0]
            }
            let remaining = pes.count - off
            let room = 184 - (hasAF ? 1 + af.count : 0)
            if remaining < room {  // last packet: fill it up with adaptation-field stuffing
                var stuffing = room - remaining
                if !hasAF {
                    hasAF = true
                    stuffing -= 1                 // the length byte itself
                    if stuffing > 0 { af = [0x00]; stuffing -= 1 }
                }
                af += [UInt8](repeating: 0xFF, count: stuffing)
            }
            var pkt: [UInt8] = [0x47, UInt8((first ? 0x40 : 0) | Int(pid >> 8)), UInt8(pid & 0xFF),
                                (hasAF ? 0x30 : 0x10) | counter(pid)]
            if hasAF { pkt.append(UInt8(af.count)); pkt += af }
            let take = 188 - pkt.count
            pkt += pes[off ..< off + take]
            out.append(contentsOf: pkt)
            off += take
            first = false
        }
        return out
    }

    private func pat() -> Data {
        section(tableID: 0x00, idExt: 1, body: Data([0x00, 0x01, UInt8(0xE0 | (Self.pmtPID >> 8)), UInt8(Self.pmtPID & 0xFF)]))
    }

    private func pmt() -> Data {
        let v = Self.videoPID
        return section(tableID: 0x02, idExt: 1, body: Data([
            UInt8(0xE0 | (v >> 8)), UInt8(v & 0xFF), 0xF0, 0x00,            // PCR PID, no program info
            streamType, UInt8(0xE0 | (v >> 8)), UInt8(v & 0xFF), 0xF0, 0x00,  // the video stream
        ]))
    }

    private func section(tableID: UInt8, idExt: UInt16, body: Data) -> Data {
        var s = Data([tableID, 0, 0, UInt8(idExt >> 8), UInt8(idExt & 0xFF), 0xC1, 0x00, 0x00])
        s.append(body)
        let len = s.count - 3 + 4
        s[1] = UInt8(0xB0 | ((len >> 8) & 0x0F))
        s[2] = UInt8(len & 0xFF)
        let crc = crc32mpeg(s)
        s.append(contentsOf: [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)])
        return s
    }

    private func psiPacket(pid: UInt16, table: Data) -> Data {
        var pkt = Data([0x47, UInt8(0x40 | (pid >> 8)), UInt8(pid & 0xFF), 0x10 | counter(pid), 0x00])
        pkt.append(table)
        pkt.append(Data(repeating: 0xFF, count: 188 - pkt.count))
        return pkt
    }

    private func crc32mpeg(_ d: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in d {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
        }
        return crc
    }
}
