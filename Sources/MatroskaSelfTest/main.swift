import Foundation
import MatroskaKit

// Usage: MatroskaSelfTest <video.h264 (Annex B, with AUDs)> <app.aac (ADTS)> <mic.aac (ADTS)> <out.mkv> [fps]
//
// Wraps an H.264 elementary stream and two AAC streams into an MKV with the same
// track layout the app produces, so the result can be validated with ffprobe/ffmpeg.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count >= 5 else { fail("usage: MatroskaSelfTest video.h264 app.aac mic.aac out.mkv [fps]") }
let fps = args.count > 5 ? Double(args[5]) ?? 30 : 30

func load(_ path: String) -> [UInt8] {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return [UInt8](data)
}

// MARK: H.264 Annex B -> access units in AVCC form

func splitNALs(_ bytes: [UInt8]) -> [ArraySlice<UInt8>] {
    var starts: [(payload: Int, code: Int)] = []
    var i = 0
    while i + 3 <= bytes.count {
        if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
            starts.append((i + 3, i))
            i += 3
        } else {
            i += 1
        }
    }
    var nals: [ArraySlice<UInt8>] = []
    for (n, s) in starts.enumerated() {
        var end = n + 1 < starts.count ? starts[n + 1].code : bytes.count
        while end > s.payload && bytes[end - 1] == 0 { end -= 1 } // trailing zero / 4-byte start code
        nals.append(bytes[s.payload..<end])
    }
    return nals
}

let nals = splitNALs(load(args[1]))
var sps: [UInt8] = []
var pps: [UInt8] = []
var accessUnits: [(data: [UInt8], key: Bool)] = []
var current: [UInt8] = []
var currentKey = false
var haveCurrent = false

func flushAU() {
    if haveCurrent && !current.isEmpty { accessUnits.append((current, currentKey)) }
    current = []
    currentKey = false
    haveCurrent = false
}

for nal in nals {
    guard let first = nal.first else { continue }
    let type = Int(first & 0x1F)
    switch type {
    case 9: flushAU(); haveCurrent = true // AUD starts a new access unit
    case 7: if sps.isEmpty { sps = Array(nal) }
    case 8: if pps.isEmpty { pps = Array(nal) }
    default:
        haveCurrent = true
        if type == 5 { currentKey = true }
        let length = UInt32(nal.count)
        current += EBMLBytes.be32(length) + nal
    }
}
flushAU()

guard sps.count >= 4, !pps.isEmpty, !accessUnits.isEmpty else { fail("no SPS/PPS/frames found (encode with aud=1)") }

enum EBMLBytes {
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
}

// avcC
var avcC: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1, UInt8(sps.count >> 8), UInt8(sps.count & 0xFF)]
avcC += sps
avcC += [1, UInt8(pps.count >> 8), UInt8(pps.count & 0xFF)]
avcC += pps

// Dimensions from the SPS are awkward to parse; take them from the environment (defaults match the CI clip).
let width = Int(ProcessInfo.processInfo.environment["MKV_W"] ?? "") ?? 640
let height = Int(ProcessInfo.processInfo.environment["MKV_H"] ?? "") ?? 360

// MARK: ADTS -> raw AAC packets

func adtsPackets(_ bytes: [UInt8]) -> [[UInt8]] {
    var packets: [[UInt8]] = []
    var i = 0
    while i + 7 <= bytes.count {
        guard bytes[i] == 0xFF, (bytes[i + 1] & 0xF0) == 0xF0 else { i += 1; continue }
        let hasCRC = (bytes[i + 1] & 0x01) == 0
        let frameLength = (Int(bytes[i + 3] & 0x03) << 11) | (Int(bytes[i + 4]) << 3) | (Int(bytes[i + 5]) >> 5)
        let headerLength = hasCRC ? 9 : 7
        guard frameLength >= headerLength, i + frameLength <= bytes.count else { break }
        packets.append(Array(bytes[(i + headerLength)..<(i + frameLength)]))
        i += frameLength
    }
    return packets
}

let appPackets = adtsPackets(load(args[2]))
let micPackets = adtsPackets(load(args[3]))
guard !appPackets.isEmpty, !micPackets.isEmpty else { fail("no AAC packets found") }

// AudioSpecificConfig for AAC-LC, 48 kHz, stereo.
let asc: [UInt8] = [0x11, 0x90]

do {
    let writer = try MatroskaWriter(
        path: args[4],
        video: .init(width: width, height: height, frameRate: fps, codecPrivate: avcC),
        audio: [
            .init(name: "Application Audio", codecPrivate: asc, sampleRate: 48000, channels: 2, isDefault: true),
            .init(name: "Microphone", codecPrivate: asc, sampleRate: 48000, channels: 2, isDefault: false),
        ])

    // Feed the three streams the way the app does: independently, roughly in time order,
    // with the audio slightly out of step with the video to exercise the reorder buffer.
    var videoIndex = 0, appIndex = 0, micIndex = 0
    func videoTime(_ n: Int) -> Int64 { Int64(Double(n) * 1000.0 / fps) }
    func audioTime(_ n: Int) -> Int64 { Int64(Double(n) * 1024.0 * 1000.0 / 48000.0) }
    while videoIndex < accessUnits.count || appIndex < appPackets.count || micIndex < micPackets.count {
        if videoIndex < accessUnits.count, appIndex >= appPackets.count || videoTime(videoIndex) <= audioTime(appIndex) + 120 {
            let au = accessUnits[videoIndex]
            writer.addFrame(track: 1, timestampMs: videoTime(videoIndex), keyframe: au.key, data: au.data)
            videoIndex += 1
        }
        if appIndex < appPackets.count {
            writer.addFrame(track: 2, timestampMs: audioTime(appIndex), keyframe: true, data: appPackets[appIndex])
            appIndex += 1
        }
        if micIndex < micPackets.count {
            writer.addFrame(track: 3, timestampMs: audioTime(micIndex), keyframe: true, data: micPackets[micIndex])
            micIndex += 1
        }
    }
    writer.finish()
    if let error = writer.error { fail(error) }
    print("wrote \(args[4]): \(accessUnits.count) video frames, \(appPackets.count) app / \(micPackets.count) mic AAC packets, \(writer.bytesWritten) bytes")
} catch {
    fail("\(error)")
}
