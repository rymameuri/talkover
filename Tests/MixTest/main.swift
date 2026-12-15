// End-to-end test of the capture + mixdown engine, no screen or mic needed.
//
// Feeds CaptureWriter the same kind of buffers ScreenCaptureKit delivers, in real time:
//   • video frames (1280×720 BGRA, 30 fps)
//   • "computer audio": 440 Hz tone, 48 kHz stereo float, the whole time
//   • "microphone": 1000 Hz tone, 44.1 kHz stereo float (like a stereo USB mic), only from 2 s to 4 s
// then mixes the result with every priority setting and checks the levels.
//
// Run with:  ./Tests/run.sh

import Foundation
import AVFoundation
import CoreVideo

let duration = 6.0
let hostOffset = 1000.0   // ScreenCaptureKit timestamps are host-clock times, not zero-based
var failures = 0

func check(_ ok: Bool, _ message: String) {
    print("  \(ok ? "PASS" : "FAIL")  \(message)")
    if !ok { failures += 1 }
}

// MARK: Synthetic buffers

func videoBuffer(at t: Double) -> CMSampleBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    CVPixelBufferLockBaseAddress(pb!, [])
    memset(CVPixelBufferGetBaseAddress(pb!), Int32(t * 40) & 0xff, CVPixelBufferGetDataSize(pb!))
    CVPixelBufferUnlockBaseAddress(pb!, [])
    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb!, formatDescriptionOut: &format)
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                    presentationTimeStamp: CMTime(seconds: t + hostOffset, preferredTimescale: 600),
                                    decodeTimeStamp: .invalid)
    var sb: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb!, formatDescription: format!,
                                             sampleTiming: &timing, sampleBufferOut: &sb)
    return sb!
}

func audioBuffer(at t: Double, frames: Int, rate: Double, sample: (Double) -> Float) -> CMSampleBuffer {
    let channels = 2
    var asbd = AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
        mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                   magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                    presentationTimeStamp: CMTime(seconds: t + hostOffset, preferredTimescale: CMTimeScale(rate)),
                                    decodeTimeStamp: .invalid)
    var sb: CMSampleBuffer?
    CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                         formatDescription: format, sampleCount: frames, sampleTimingEntryCount: 1,
                         sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sb)
    let list = AudioBufferList.allocate(maximumBuffers: channels)
    defer { free(list.unsafeMutablePointer) }
    var pointers: [UnsafeMutablePointer<Float>] = []
    for c in 0..<channels {
        let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        for i in 0..<frames { p[i] = sample(t + Double(i) / rate) }
        list[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: p)
        pointers.append(p)
    }
    CMSampleBufferSetDataBufferFromAudioBufferList(sb!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                   flags: 0, bufferList: list.unsafePointer)
    pointers.forEach { $0.deallocate() }
    return sb!
}

func systemSample(_ t: Double) -> Float { Float(0.5 * sin(2 * .pi * 440 * t)) }
func micSample(_ t: Double) -> Float {
    let talking = t >= 2 && t < 4
    return Float((talking ? 0.5 : 0.0005) * sin(2 * .pi * 1000 * t))
}

// MARK: Analysis

/// Amplitude of a pure tone `freq` between `from` and `to` seconds in the file's (mono-mixed) audio.
func toneLevels(_ url: URL) async throws -> (Double, Double, Double) -> Double {
    let asset = AVURLAsset(url: url)
    let track = try await asset.loadTracks(withMediaType: .audio)[0]
    let reader = try AVAssetReader(asset: asset)
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ])
    reader.add(out)
    reader.startReading()
    var samples: [Float] = []
    while let b = out.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(b) {
        let n = CMBlockBufferGetDataLength(block)
        var chunk = [Float](repeating: 0, count: n / 4)
        chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: $0.baseAddress!) }
        samples += chunk
    }
    return { freq, from, to in
        let a = Int(from * 48_000), b = min(Int(to * 48_000), samples.count)
        var re = 0.0, im = 0.0
        for i in a..<b {
            let phase = 2 * Double.pi * freq * Double(i - a) / 48_000
            re += Double(samples[i]) * cos(phase)
            im += Double(samples[i]) * sin(phase)
        }
        return 2 * (re * re + im * im).squareRoot() / Double(b - a)
    }
}

// MARK: Run

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("talkover-test-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

print("Recording \(Int(duration)) s of synthetic screen + audio in real time…")
let raw = dir.appendingPathComponent("raw.mov")
let writer = try CaptureWriter(url: raw, width: 1280, height: 720, system: true, micChannels: 2)

var nextVideo = 0.0, nextSystem = 0.0, nextMic = 0.0
let start = Date()
while min(nextVideo, nextSystem, nextMic) < duration {
    let t = min(nextVideo, nextSystem, nextMic)
    let wait = t - Date().timeIntervalSince(start)
    if wait > 0 { usleep(UInt32(wait * 1_000_000)) }
    if t == nextVideo {
        let b = videoBuffer(at: t); writer.queue.sync { writer.appendVideo(b) }; nextVideo += 1.0 / 30
    } else if t == nextSystem {
        let b = audioBuffer(at: t, frames: 1024, rate: 48_000, sample: systemSample)
        writer.queue.sync { writer.appendAudio(b, isMic: false) }; nextSystem += 1024.0 / 48_000
    } else {
        let b = audioBuffer(at: t, frames: 1024, rate: 44_100, sample: micSample)
        writer.queue.sync { writer.appendAudio(b, isMic: true) }; nextMic += 1024.0 / 44_100
    }
}
try await writer.finish()

print("Raw capture file:")
let rawAudio = try await AVURLAsset(url: raw).loadTracks(withMediaType: .audio)
var names: [String] = []
for track in rawAudio {
    let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(try await track.load(.formatDescriptions)[0])!.pointee
    let items = AVMetadataItem.metadataItems(from: try await track.load(.metadata), filteredByIdentifier: .quickTimeUserDataTrackName)
    let name = try await items.first?.load(.stringValue) ?? "?"
    names.append(name)
    check(asbd.mSampleRate == 48_000 && asbd.mChannelsPerFrame == 2, "\(name) track: 48 kHz stereo")
}
check(names.sorted() == ["Computer audio", "Microphone"], "computer audio and mic are separate, labelled tracks")

var computerLevel: [String: Double] = [:]
var micLevel: [String: Double] = [:]

for (priority, duck) in [(AudioPriority.voice, true), (.voice, false), (.balanced, false), (.computer, false)] {
    let name = "\(priority.label)\(duck ? " + ducking" : "")"
    print("Mix: \(name)")
    let out = dir.appendingPathComponent("out.mp4")
    try await Exporter.mixdown(from: raw, to: out, mix: MixSettings(priority: priority, duckWhileTalking: duck))

    let asset = AVURLAsset(url: out)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    check(audioTracks.count == 1 && videoTracks.count == 1, "MP4 has one video track and one mixed audio track")

    let level = try await toneLevels(out)
    let before = level(440, 0.5, 1.5), during = level(440, 2.5, 3.5), after = level(440, 5.0, 5.8)
    let mic = level(1000, 2.5, 3.5)
    print(String(format: "        computer audio before/during/after talking: %.3f / %.3f / %.3f   mic: %.3f", before, during, after, mic))
    check(mic > 0.01, "mic is audible while talking")
    if priority == .balanced {
        // Both inputs are 0.5 stereo, so with equal volumes they must come out equally loud
        // (a stereo mic folded to mono would come out louder).
        check(abs(mic / before - 1) < 0.08, String(format: "stereo mic and computer audio come out equally loud (%.2f vs %.2f)", mic, before))
    }
    check(level(1000, 0.5, 1.5) < mic * 0.05, "mic is silent when not talking")
    if duck {
        check(during < before * 0.45, "computer audio is turned down while talking")
        check(after > before * 0.9, "computer audio comes back up after talking")
    } else {
        check(abs(during - before) < before * 0.1, "computer audio stays level")
        computerLevel[priority.rawValue] = before
        micLevel[priority.rawValue] = mic
    }
    try FileManager.default.removeItem(at: out)
}

print("Priority balance:")
if let v = computerLevel["voice"], let c = computerLevel["computer"], let mv = micLevel["voice"], let mc = micLevel["computer"] {
    check(abs(v / c - 0.5) < 0.06, String(format: "\"My voice\" plays computer audio at half volume (%.2f×)", v / c))
    check(abs(mc / mv - 0.45) < 0.06, String(format: "\"Computer audio\" plays the mic at 45%% (%.2f×)", mc / mv))
}

print(failures == 0 ? "\nAll checks passed." : "\n\(failures) check(s) failed.")
exit(failures == 0 ? 0 : 1)
