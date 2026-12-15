// Capture + mixdown engine. No UI or ScreenCaptureKit types here, so it can be tested on its own (see Tests/).
import Foundation
import AVFoundation

// MARK: - Audio priority

enum AudioPriority: String, CaseIterable, Identifiable {
    case voice, balanced, computer

    var id: String { rawValue }

    var label: String {
        switch self {
        case .voice: return "My voice"
        case .balanced: return "Equal"
        case .computer: return "Computer audio"
        }
    }

    var hint: String {
        switch self {
        case .voice: return "Your mic is loudest; computer audio sits underneath."
        case .balanced: return "Mic and computer audio at the same level."
        case .computer: return "Computer audio is loudest; your mic sits underneath."
        }
    }

    var micVolume: Float {
        switch self {
        case .voice: return 1.0
        case .balanced: return 0.85
        case .computer: return 0.45
        }
    }

    var systemVolume: Float {
        switch self {
        case .voice: return 0.5
        case .balanced: return 0.85
        case .computer: return 1.0
        }
    }
}

struct MixSettings {
    var priority: AudioPriority
    var duckWhileTalking: Bool
}

// MARK: - Errors

enum RecorderError: LocalizedError {
    case micDenied, noDisplay, noVideo, export(String)

    var errorDescription: String? {
        switch self {
        case .micDenied: return "Microphone access was denied. Allow it in System Settings › Privacy & Security › Microphone, or turn off the microphone toggle."
        case .noDisplay: return "No screen found to record."
        case .noVideo: return "The recording contained no video."
        case .export(let msg): return "Couldn't save the recording: \(msg)"
        }
    }
}

// MARK: - Raw capture file
// Video + computer audio + mic, kept as separate, labelled tracks so the mix can be
// balanced afterwards. The mic keeps its own channel count (mono or stereo): folding a
// stereo mic down to mono here would sum both sides and double its volume.

final class CaptureWriter {
    let url: URL
    let queue = DispatchQueue(label: "talkover.capture")

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let systemInput: AVAssetWriterInput?
    private let micInput: AVAssetWriterInput?
    private var started = false
    private var finished = false
    private var startTime = CMTime.invalid

    static let systemTrackTitle = "Computer audio"
    static let micTrackTitle = "Microphone"

    /// `micChannels`: nil = don't record the mic; otherwise 1 or 2.
    init(url: URL, width: Int, height: Int, system: Bool, micChannels: Int?) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let useHEVC = width > 4096 || height > 2304
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(8_000_000, width * height * 4),
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ])
        video.expectsMediaDataInRealTime = true
        writer.add(video)
        videoInput = video

        if system {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.pcmSettings(channels: 2))
            input.expectsMediaDataInRealTime = true
            input.metadata = [Self.titleItem(Self.systemTrackTitle)]
            writer.add(input)
            systemInput = input
        } else {
            systemInput = nil
        }

        if let micChannels {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: Self.pcmSettings(channels: min(max(micChannels, 1), 2)))
            input.expectsMediaDataInRealTime = true
            input.metadata = [Self.titleItem(Self.micTrackTitle)]
            writer.add(input)
            micInput = input
        } else {
            micInput = nil
        }
    }

    static func titleItem(_ title: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeUserDataTrackName
        item.value = title as NSString
        return item
    }

    static func pcmSettings(channels: Int) -> [String: Any] {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
        ]
    }

    // Call on `queue`.
    func appendVideo(_ buffer: CMSampleBuffer) {
        guard !finished else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        if !started {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: pts)
            startTime = pts
            started = true
        }
        if videoInput.isReadyForMoreMediaData {
            videoInput.append(buffer)
        }
    }

    // Call on `queue`.
    func appendAudio(_ buffer: CMSampleBuffer, isMic: Bool) {
        guard started, !finished, let input = isMic ? micInput : systemInput else { return }
        guard CMSampleBufferGetPresentationTimeStamp(buffer) >= startTime else { return }
        if input.isReadyForMoreMediaData {
            input.append(buffer)
        }
    }

    func finish() async throws {
        let wasStarted: Bool = await withCheckedContinuation { cont in
            queue.async {
                self.finished = true
                cont.resume(returning: self.started)
            }
        }
        guard wasStarted else {
            writer.cancelWriting()
            throw RecorderError.noVideo
        }
        videoInput.markAsFinished()
        systemInput?.markAsFinished()
        micInput?.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw RecorderError.export(writer.error?.localizedDescription ?? "couldn't finish the file")
        }
    }
}

// MARK: - Export: balance + duck + mix audio into one track, copy video as-is

enum Exporter {
    static func mixdown(from src: URL, to dst: URL, mix: MixSettings) async throws {
        let asset = AVURLAsset(url: src)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else { throw RecorderError.noVideo }

        // Find the computer-audio and mic tracks by the names CaptureWriter gave them.
        var systemTrack: AVAssetTrack?
        var micTrack: AVAssetTrack?
        for track in try await asset.loadTracks(withMediaType: .audio) {
            guard try await !track.load(.formatDescriptions).isEmpty else { continue }  // no samples
            let names = AVMetadataItem.metadataItems(from: try await track.load(.metadata),
                                                     filteredByIdentifier: .quickTimeUserDataTrackName)
            let name = try await names.first?.load(.stringValue)
            if name == CaptureWriter.micTrackTitle { micTrack = track } else { systemTrack = track }
        }

        try? FileManager.default.removeItem(at: dst)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: dst, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []

        let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)
        let videoFormat = try await videoTrack.load(.formatDescriptions).first
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoIn.transform = try await videoTrack.load(.preferredTransform)
        writer.add(videoIn)
        pairs.append((videoOut, videoIn))

        let audioTracks = [systemTrack, micTrack].compactMap { $0 }
        if !audioTracks.isEmpty {
            let audioMix = AVMutableAudioMix()
            var params: [AVMutableAudioMixInputParameters] = []
            let both = systemTrack != nil && micTrack != nil

            if let micTrack {
                let p = AVMutableAudioMixInputParameters(track: micTrack)
                p.setVolume(both ? mix.priority.micVolume : 1.0, at: .zero)
                params.append(p)
            }
            if let systemTrack {
                let p = AVMutableAudioMixInputParameters(track: systemTrack)
                let base = both ? mix.priority.systemVolume : 1.0
                p.setVolume(base, at: .zero)
                if both, mix.duckWhileTalking, let micTrack {
                    let ducked = base * 0.3
                    for range in try await speechRanges(in: asset, track: micTrack) {
                        // Fade down just before speech starts, back up shortly after it ends.
                        let downStart = max(0.05, range.start - 0.2)
                        p.setVolumeRamp(fromStartVolume: base, toEndVolume: ducked,
                                        timeRange: CMTimeRange(start: seconds(downStart), duration: seconds(range.start - downStart + 0.001)))
                        p.setVolumeRamp(fromStartVolume: ducked, toEndVolume: base,
                                        timeRange: CMTimeRange(start: seconds(range.end), duration: seconds(0.4)))
                    }
                }
                params.append(p)
            }
            audioMix.inputParameters = params

            let audioOut = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            audioOut.audioMix = audioMix
            reader.add(audioOut)
            let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            writer.add(audioIn)
            pairs.append((audioOut, audioIn))
        }

        guard reader.startReading() else { throw RecorderError.export(reader.error?.localizedDescription ?? "read failed") }
        guard writer.startWriting() else { throw RecorderError.export(writer.error?.localizedDescription ?? "write failed") }
        writer.startSession(atSourceTime: .zero)

        await withTaskGroup(of: Void.self) { group in
            for (index, (output, input)) in pairs.enumerated() {
                group.addTask {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let queue = DispatchQueue(label: "talkover.export.\(index)")
                        var done = false
                        input.requestMediaDataWhenReady(on: queue) {
                            guard !done else { return }
                            while input.isReadyForMoreMediaData {
                                if let buffer = output.copyNextSampleBuffer(), input.append(buffer) {
                                    continue
                                }
                                done = true
                                input.markAsFinished()
                                cont.resume()
                                return
                            }
                        }
                    }
                }
            }
        }

        if reader.status == .failed {
            writer.cancelWriting()
            throw RecorderError.export(reader.error?.localizedDescription ?? "read failed")
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw RecorderError.export(writer.error?.localizedDescription ?? "write failed")
        }
    }

    private static func seconds(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 48_000) }

    /// Finds when someone is talking into the mic: 50 ms loudness windows compared against the
    /// track's own background-noise level, merged into continuous stretches.
    static func speechRanges(in asset: AVAsset, track: AVAssetTrack) async throws -> [(start: Double, end: Double)] {
        let rate = 48_000.0
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(out)
        guard reader.startReading() else { return [] }

        let window = Int(rate * 0.05)
        var levels: [Float] = []          // dBFS per window
        var firstTime: Double?
        var sumSquares: Float = 0
        var count = 0

        while let buffer = out.copyNextSampleBuffer() {
            if firstTime == nil { firstTime = CMSampleBufferGetPresentationTimeStamp(buffer).seconds }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            samples.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            for s in samples {
                sumSquares += s * s
                count += 1
                if count == window {
                    let rms = (sumSquares / Float(window)).squareRoot()
                    levels.append(20 * log10(max(rms, 1e-7)))
                    sumSquares = 0
                    count = 0
                }
            }
        }
        guard !levels.isEmpty else { return [] }

        let sorted = levels.sorted()
        let noiseFloor = sorted[Int(Double(sorted.count - 1) * 0.2)]
        let threshold = max(noiseFloor + 12, -50)
        let base = firstTime ?? 0

        var ranges: [(start: Double, end: Double)] = []
        for (i, level) in levels.enumerated() where level > threshold {
            let t = base + Double(i) * 0.05
            if let last = ranges.last, t - last.end < 0.8 {
                ranges[ranges.count - 1].end = t + 0.05
            } else {
                ranges.append((t, t + 0.05))
            }
        }
        // Ignore clicks and bumps shorter than 150 ms; hold the duck a little after speech ends.
        return ranges
            .filter { $0.end - $0.start >= 0.15 }
            .map { ($0.start, $0.end + 0.25) }
    }
}
