import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// MARK: - EBML primitives

enum EBML {
    // Element IDs (already include their length-marker bits).
    static let header: UInt32 = 0x1A45DFA3
    static let segment: UInt32 = 0x18538067
    static let seekHead: UInt32 = 0x114D9B74
    static let seek: UInt32 = 0x4DBB
    static let seekID: UInt32 = 0x53AB
    static let seekPosition: UInt32 = 0x53AC
    static let info: UInt32 = 0x1549A966
    static let timecodeScale: UInt32 = 0x2AD7B1
    static let duration: UInt32 = 0x4489
    static let muxingApp: UInt32 = 0x4D80
    static let writingApp: UInt32 = 0x5741
    static let dateUTC: UInt32 = 0x4461
    static let tracks: UInt32 = 0x1654AE6B
    static let trackEntry: UInt32 = 0xAE
    static let trackNumber: UInt32 = 0xD7
    static let trackUID: UInt32 = 0x73C5
    static let trackType: UInt32 = 0x83
    static let flagEnabled: UInt32 = 0xB9
    static let flagDefault: UInt32 = 0x88
    static let flagLacing: UInt32 = 0x9C
    static let defaultDuration: UInt32 = 0x23E383
    static let name: UInt32 = 0x536E
    static let language: UInt32 = 0x22B59C
    static let codecID: UInt32 = 0x86
    static let codecPrivate: UInt32 = 0x63A2
    static let video: UInt32 = 0xE0
    static let pixelWidth: UInt32 = 0xB0
    static let pixelHeight: UInt32 = 0xBA
    static let audio: UInt32 = 0xE1
    static let samplingFrequency: UInt32 = 0xB5
    static let channels: UInt32 = 0x9F
    static let cluster: UInt32 = 0x1F43B675
    static let timestamp: UInt32 = 0xE7
    static let simpleBlock: UInt32 = 0xA3
    static let cues: UInt32 = 0x1C53BB6B
    static let cuePoint: UInt32 = 0xBB
    static let cueTime: UInt32 = 0xB3
    static let cueTrackPositions: UInt32 = 0xB7
    static let cueTrack: UInt32 = 0xF7
    static let cueClusterPosition: UInt32 = 0xF1

    /// "Unknown size" marker, 8-byte form.
    static let unknownSize: [UInt8] = [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]

    static func idBytes(_ id: UInt32) -> [UInt8] {
        var out: [UInt8] = []
        var started = false
        for shift in stride(from: 24, through: 0, by: -8) {
            let byte = UInt8((id >> UInt32(shift)) & 0xFF)
            if byte != 0 || started || shift == 0 {
                started = true
                out.append(byte)
            }
        }
        return out
    }

    /// Smallest valid EBML size (vint) for `n`.
    static func size(_ n: UInt64) -> [UInt8] {
        var len = 1
        while len < 8 && n >= (UInt64(1) << UInt64(7 * len)) - 1 { len += 1 }
        var out = [UInt8](repeating: 0, count: len)
        var v = n
        for i in stride(from: len - 1, through: 0, by: -1) {
            out[i] = UInt8(v & 0xFF)
            v >>= 8
        }
        out[0] |= UInt8(0x80 >> (len - 1))
        return out
    }

    /// Fixed 8-byte size (vint) for `n` — used where we patch the value later.
    static func size8(_ n: UInt64) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 8)
        var v = n
        for i in stride(from: 7, through: 1, by: -1) {
            out[i] = UInt8(v & 0xFF)
            v >>= 8
        }
        out[0] = 0x01
        return out
    }

    static func bigEndian(_ value: UInt64, bytes: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: bytes)
        var v = value
        for i in stride(from: bytes - 1, through: 0, by: -1) {
            out[i] = UInt8(v & 0xFF)
            v >>= 8
        }
        return out
    }

    static func element(_ id: UInt32, payload: [UInt8]) -> [UInt8] {
        idBytes(id) + size(UInt64(payload.count)) + payload
    }

    static func master(_ id: UInt32, _ children: [[UInt8]]) -> [UInt8] {
        element(id, payload: children.flatMap { $0 })
    }

    static func uint(_ id: UInt32, _ value: UInt64) -> [UInt8] {
        var len = 1
        while len < 8 && value >= (UInt64(1) << UInt64(8 * len)) { len += 1 }
        return element(id, payload: bigEndian(value, bytes: len))
    }

    /// Unsigned integer in a fixed 8-byte payload (patchable in place).
    static func uint8Byte(_ id: UInt32, _ value: UInt64) -> [UInt8] {
        element(id, payload: bigEndian(value, bytes: 8))
    }

    static func float64(_ id: UInt32, _ value: Double) -> [UInt8] {
        element(id, payload: bigEndian(value.bitPattern, bytes: 8))
    }

    static func float32(_ id: UInt32, _ value: Float) -> [UInt8] {
        element(id, payload: bigEndian(UInt64(value.bitPattern), bytes: 4))
    }

    static func int64(_ id: UInt32, _ value: Int64) -> [UInt8] {
        element(id, payload: bigEndian(UInt64(bitPattern: value), bytes: 8))
    }

    static func string(_ id: UInt32, _ value: String) -> [UInt8] {
        element(id, payload: Array(value.utf8))
    }

    static func binary(_ id: UInt32, _ value: [UInt8]) -> [UInt8] {
        element(id, payload: value)
    }
}

// MARK: - Writer

/// Streaming, crash-tolerant Matroska writer.
///
/// * The Segment and every open Cluster are written with an *unknown size*, so a
///   file that is cut off by a crash / power loss / kernel panic is still a
///   playable MKV (everything up to the last flushed cluster).
/// * Data goes to disk continuously and is `fsync`ed about once per second.
/// * On a clean `finish()` the real sizes, the duration, a SeekHead entry and a
///   Cues index are written so the file is fully seekable.
///
/// Not thread-safe: call every method from one serial queue.
public final class MatroskaWriter {
    public struct VideoConfig {
        public var width: Int
        public var height: Int
        public var frameRate: Double
        public var codecID: String
        public var codecPrivate: [UInt8]
        public init(width: Int, height: Int, frameRate: Double, codecID: String = "V_MPEG4/ISO/AVC",
                    codecPrivate: [UInt8]) {
            self.width = width
            self.height = height
            self.frameRate = frameRate
            self.codecID = codecID
            self.codecPrivate = codecPrivate
        }
    }

    public struct AudioConfig {
        public var name: String
        public var codecID: String
        public var codecPrivate: [UInt8]
        public var sampleRate: Double
        public var channels: Int
        public var isDefault: Bool
        public init(name: String, codecID: String = "A_AAC", codecPrivate: [UInt8], sampleRate: Double,
                    channels: Int, isDefault: Bool) {
            self.name = name
            self.codecID = codecID
            self.codecPrivate = codecPrivate
            self.sampleRate = sampleRate
            self.channels = channels
            self.isDefault = isDefault
        }
    }

    public enum WriterError: Error, CustomStringConvertible {
        case cannotOpen(path: String, errno: Int32)
        public var description: String {
            switch self {
            case let .cannotOpen(path, code):
                return "Cannot create \(path): \(String(cString: strerror(code)))"
            }
        }
    }

    /// Track number of the video track. Audio tracks are 2, 3, ...
    public static let videoTrack = 1

    private struct Block {
        var track: Int
        var timestamp: Int64
        var keyframe: Bool
        var data: [UInt8]
    }

    private struct CuePoint {
        var time: Int64
        var clusterPosition: UInt64
    }

    // Tunables
    private let reorderWindowMs: Int64 = 400
    private let minClusterMs: Int64 = 1000
    private let syncIntervalMs: Int64 = 1000

    private var fd: Int32
    private var offset: UInt64 = 0
    private var segmentSizePos: UInt64 = 0
    private var segmentDataStart: UInt64 = 0
    private var durationPos: UInt64 = 0
    private var cuesSeekPos: UInt64 = 0

    private var pending: [Block] = []
    private var maxSeenTimestamp: Int64 = 0
    private var maxWrittenTimestamp: Int64 = 0

    private var clusterStart: UInt64?
    private var clusterTimestamp: Int64 = 0
    private var cuePoints: [CuePoint] = []
    private var lastSyncTimestamp: Int64 = 0
    private var finished = false

    /// First write error, if any. Once set, further frames are dropped.
    public private(set) var error: String?

    /// Bytes written to the file so far.
    public var bytesWritten: UInt64 { offset }

    public init(path: String, video: VideoConfig, audio: [AudioConfig],
                writingApp: String = "MantraAppCapture") throws {
        fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if fd < 0 { throw WriterError.cannotOpen(path: path, errno: errno) }
        writeHeader(video: video, audio: audio, writingApp: writingApp)
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    // MARK: Header

    private func writeHeader(video: VideoConfig, audio: [AudioConfig], writingApp: String) {
        let ebmlHeader = EBML.master(EBML.header, [
            EBML.uint(0x4286, 1), // EBMLVersion
            EBML.uint(0x42F7, 1), // EBMLReadVersion
            EBML.uint(0x42F2, 4), // EBMLMaxIDLength
            EBML.uint(0x42F3, 8), // EBMLMaxSizeLength
            EBML.string(0x4282, "matroska"), // DocType
            EBML.uint(0x4287, 4), // DocTypeVersion
            EBML.uint(0x4285, 2), // DocTypeReadVersion
        ])
        append(ebmlHeader)

        // Segment, unknown size for now (patched in finish()).
        append(EBML.idBytes(EBML.segment))
        segmentSizePos = offset
        append(EBML.unknownSize)
        segmentDataStart = offset

        // Info.
        let appleEpochNs: Int64 = Int64((Date().timeIntervalSince1970 - 978_307_200.0) * 1_000_000_000.0)
        let infoBody: [UInt8] =
            EBML.uint(EBML.timecodeScale, 1_000_000) + // 1 ms
            EBML.string(EBML.muxingApp, "MatroskaKit") +
            EBML.string(EBML.writingApp, writingApp) +
            EBML.int64(EBML.dateUTC, appleEpochNs) +
            EBML.float64(EBML.duration, 0) // last element: its 8 data bytes are patched at the end
        let info = EBML.idBytes(EBML.info) + EBML.size(UInt64(infoBody.count)) + infoBody

        // Tracks.
        var entries: [[UInt8]] = []
        entries.append(EBML.master(EBML.trackEntry, [
            EBML.uint(EBML.trackNumber, UInt64(MatroskaWriter.videoTrack)),
            EBML.uint(EBML.trackUID, 0xA1),
            EBML.uint(EBML.trackType, 1),
            EBML.uint(EBML.flagEnabled, 1),
            EBML.uint(EBML.flagDefault, 1),
            EBML.uint(EBML.flagLacing, 0),
            EBML.uint(EBML.defaultDuration, UInt64(1_000_000_000.0 / max(video.frameRate, 1))),
            EBML.string(EBML.name, "Screen"),
            EBML.string(EBML.language, "und"),
            EBML.string(EBML.codecID, video.codecID),
            EBML.binary(EBML.codecPrivate, video.codecPrivate),
            EBML.master(EBML.video, [
                EBML.uint(EBML.pixelWidth, UInt64(video.width)),
                EBML.uint(EBML.pixelHeight, UInt64(video.height)),
            ]),
        ]))
        for (index, track) in audio.enumerated() {
            let number = index + 2
            entries.append(EBML.master(EBML.trackEntry, [
                EBML.uint(EBML.trackNumber, UInt64(number)),
                EBML.uint(EBML.trackUID, UInt64(0xA0 + number)),
                EBML.uint(EBML.trackType, 2),
                EBML.uint(EBML.flagEnabled, 1),
                EBML.uint(EBML.flagDefault, track.isDefault ? 1 : 0),
                EBML.uint(EBML.flagLacing, 0),
                EBML.string(EBML.name, track.name),
                EBML.string(EBML.language, "und"),
                EBML.string(EBML.codecID, track.codecID),
                EBML.binary(EBML.codecPrivate, track.codecPrivate),
                EBML.master(EBML.audio, [
                    EBML.float32(EBML.samplingFrequency, Float(track.sampleRate)),
                    EBML.uint(EBML.channels, UInt64(track.channels)),
                ]),
            ]))
        }
        let tracks = EBML.master(EBML.tracks, entries)

        // SeekHead: positions are fixed 8-byte values so its length never changes.
        func seekEntry(_ id: UInt32, _ position: UInt64) -> [UInt8] {
            EBML.master(EBML.seek, [
                EBML.binary(EBML.seekID, EBML.idBytes(id)),
                EBML.uint8Byte(EBML.seekPosition, position),
            ])
        }
        func makeSeekHead(info: UInt64, tracks: UInt64, cues: UInt64) -> [UInt8] {
            EBML.master(EBML.seekHead, [
                seekEntry(EBML.info, info),
                seekEntry(EBML.tracks, tracks),
                seekEntry(EBML.cues, cues),
            ])
        }
        let seekHeadLength = UInt64(makeSeekHead(info: 0, tracks: 0, cues: 0).count)
        let infoPosition = seekHeadLength
        let tracksPosition = infoPosition + UInt64(info.count)
        let seekHead = makeSeekHead(info: infoPosition, tracks: tracksPosition, cues: 0)

        // The Cues SeekPosition value is the last 8 bytes of the SeekHead.
        cuesSeekPos = offset + seekHeadLength - 8
        append(seekHead)
        durationPos = offset + UInt64(info.count) - 8
        append(info)
        append(tracks)
        sync()
    }

    // MARK: Public API

    /// Queue one encoded frame / packet.
    /// - Parameters:
    ///   - track: 1 = video, 2... = audio tracks in the order given at init.
    ///   - timestampMs: presentation time in milliseconds from the start of the recording.
    public func addFrame(track: Int, timestampMs: Int64, keyframe: Bool, data: [UInt8]) {
        guard !finished, error == nil else { return }
        let block = Block(track: track, timestamp: timestampMs, keyframe: keyframe, data: data)

        // Insert sorted by timestamp (stable), scanning from the back: new blocks are almost
        // always the newest.
        var index = pending.count
        while index > 0 && pending[index - 1].timestamp > block.timestamp { index -= 1 }
        pending.insert(block, at: index)
        maxSeenTimestamp = max(maxSeenTimestamp, timestampMs)

        let horizon = maxSeenTimestamp - reorderWindowMs
        var flushCount = 0
        while flushCount < pending.count && pending[flushCount].timestamp <= horizon { flushCount += 1 }
        if flushCount > 0 {
            for i in 0..<flushCount { emitBlock(pending[i]) }
            pending.removeFirst(flushCount)
        }
    }

    /// Write everything that is still buffered, close the last cluster, write Cues and patch sizes.
    public func finish() {
        guard !finished else { return }
        finished = true
        for block in pending { emitBlock(block) }
        pending.removeAll()
        closeCluster()

        if error == nil, !cuePoints.isEmpty {
            let cuesPosition = offset - segmentDataStart
            var cuePointElements: [[UInt8]] = []
            for cue in cuePoints {
                cuePointElements.append(EBML.master(EBML.cuePoint, [
                    EBML.uint(EBML.cueTime, UInt64(max(cue.time, 0))),
                    EBML.master(EBML.cueTrackPositions, [
                        EBML.uint(EBML.cueTrack, UInt64(MatroskaWriter.videoTrack)),
                        EBML.uint(EBML.cueClusterPosition, cue.clusterPosition),
                    ]),
                ]))
            }
            append(EBML.master(EBML.cues, cuePointElements))
            patch(at: cuesSeekPos, EBML.bigEndian(cuesPosition, bytes: 8))
        }

        patch(at: durationPos, EBML.bigEndian(Double(maxWrittenTimestamp).bitPattern, bytes: 8))
        patch(at: segmentSizePos, EBML.size8(offset - segmentDataStart))
        sync()
        close(fd)
        fd = -1
    }

    // MARK: Clusters / blocks

    private func emitBlock(_ block: Block) {
        let isVideoKeyframe = block.track == MatroskaWriter.videoTrack && block.keyframe

        var needsNewCluster = clusterStart == nil
        if !needsNewCluster {
            let relative = block.timestamp - clusterTimestamp
            if relative > Int64(Int16.max) || relative < Int64(Int16.min) {
                needsNewCluster = true
            } else if isVideoKeyframe && relative >= minClusterMs {
                needsNewCluster = true
            }
        }
        if needsNewCluster {
            closeCluster()
            openCluster(timestamp: block.timestamp)
        }

        if isVideoKeyframe, let start = clusterStart {
            cuePoints.append(CuePoint(time: block.timestamp, clusterPosition: start - segmentDataStart))
        }

        let relative = Int16(block.timestamp - clusterTimestamp)
        var payload: [UInt8] = []
        payload.reserveCapacity(block.data.count + 4)
        payload.append(UInt8(0x80 | (block.track & 0x7F)))
        payload.append(contentsOf: EBML.bigEndian(UInt64(UInt16(bitPattern: relative)), bytes: 2))
        payload.append(block.keyframe ? 0x80 : 0x00)
        payload.append(contentsOf: block.data)
        append(EBML.idBytes(EBML.simpleBlock) + EBML.size(UInt64(payload.count)) + payload)

        maxWrittenTimestamp = max(maxWrittenTimestamp, block.timestamp)
        if block.timestamp - lastSyncTimestamp >= syncIntervalMs {
            lastSyncTimestamp = block.timestamp
            sync()
        }
    }

    private func openCluster(timestamp: Int64) {
        clusterStart = offset
        clusterTimestamp = max(timestamp, 0)
        append(EBML.idBytes(EBML.cluster))
        append(EBML.unknownSize)
        append(EBML.uint(EBML.timestamp, UInt64(clusterTimestamp)))
    }

    private func closeCluster() {
        guard let start = clusterStart else { return }
        // Cluster = 4-byte ID + 8-byte size field + payload.
        let payloadSize = offset - (start + 12)
        patch(at: start + 4, EBML.size8(payloadSize))
        clusterStart = nil
    }

    // MARK: Low-level I/O

    private func append(_ bytes: [UInt8]) {
        guard error == nil, fd >= 0, !bytes.isEmpty else { return }
        let ok: Bool = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < raw.count {
                let n = write(fd, base + written, raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    error = "Write failed: \(String(cString: strerror(errno)))"
                    return false
                }
                written += n
            }
            return true
        }
        if ok { offset += UInt64(bytes.count) }
    }

    private func patch(at position: UInt64, _ bytes: [UInt8]) {
        guard error == nil, fd >= 0 else { return }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = pwrite(fd, base + written, raw.count - written, off_t(position) + off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    error = "Write failed: \(String(cString: strerror(errno)))"
                    return
                }
                written += n
            }
        }
    }

    private func sync() {
        if fd >= 0 { fsync(fd) }
    }
}
