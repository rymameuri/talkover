import SwiftUI
import AppKit
import ScreenCaptureKit
import AVFoundation

// MARK: - Recorder (drives ScreenCaptureKit)

@MainActor
final class Recorder: NSObject, ObservableObject {
    enum State: Equatable { case idle, starting, recording, saving }

    @Published var state: State = .idle
    @Published var displays: [SCDisplay] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published var microphones: [AVCaptureDevice] = []
    @Published var selectedMicID: String?
    @Published var recordSystemAudio = true
    @Published var recordMicrophone = true
    @Published var hideSelf = true
    @Published var startDate: Date?
    @Published var lastSavedURL: URL?
    @Published var errorMessage: String?
    @Published var needsScreenPermission = false

    // Applied when the recording is saved, so these can be changed mid-recording.
    @Published var priority: AudioPriority = AudioPriority(rawValue: UserDefaults.standard.string(forKey: "priority") ?? "") ?? .voice {
        didSet { UserDefaults.standard.set(priority.rawValue, forKey: "priority") }
    }
    @Published var duckWhileTalking: Bool = UserDefaults.standard.object(forKey: "duck") as? Bool ?? true {
        didSet { UserDefaults.standard.set(duckWhileTalking, forKey: "duck") }
    }

    private var stream: SCStream?
    private var writer: CaptureWriter?
    private var handler: StreamHandler?

    // Load screens and microphones. The first call triggers macOS's screen-recording permission prompt.
    func refresh() async {
        loadMicrophones()
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            displays = content.displays
            if selectedDisplayID == nil || !displays.contains(where: { $0.displayID == selectedDisplayID }) {
                let main = CGMainDisplayID()
                selectedDisplayID = displays.first(where: { $0.displayID == main })?.displayID ?? displays.first?.displayID
            }
            needsScreenPermission = false
        } catch {
            needsScreenPermission = true
        }
    }

    func loadMicrophones() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        microphones = session.devices
        if let id = selectedMicID, !microphones.contains(where: { $0.uniqueID == id }) {
            selectedMicID = nil
        }
    }

    func displayName(_ display: SCDisplay) -> String {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }
        let name = screen?.localizedName ?? "Display \(display.displayID)"
        return "\(name) (\(display.width)×\(display.height))"
    }

    func toggle() {
        Task {
            switch state {
            case .idle: await start()
            case .recording: await stop()
            default: break
            }
        }
    }

    func start() async {
        guard state == .idle else { return }
        errorMessage = nil
        state = .starting
        do {
            if recordMicrophone {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if !granted { throw RecorderError.micDenied }
            }

            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            needsScreenPermission = false
            guard let display = content.displays.first(where: { $0.displayID == selectedDisplayID }) ?? content.displays.first else {
                throw RecorderError.noDisplay
            }

            var excluded: [SCRunningApplication] = []
            if hideSelf, let me = content.applications.first(where: { $0.processID == ProcessInfo.processInfo.processIdentifier }) {
                excluded = [me]
            }
            let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])

            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(CGFloat(display.width) * scale) & ~1
            config.height = Int(CGFloat(display.height) * scale) & ~1
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.queueDepth = 6
            config.showsCursor = true
            config.capturesAudio = recordSystemAudio
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            config.captureMicrophone = recordMicrophone
            if recordMicrophone, let micID = selectedMicID {
                config.microphoneCaptureDeviceID = micID
            }

            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("talkover-\(UUID().uuidString).mov")
            let writer = try CaptureWriter(url: tmp, width: config.width, height: config.height,
                                           system: recordSystemAudio,
                                           micChannels: recordMicrophone ? micChannelCount() : nil)
            let handler = StreamHandler(writer: writer)

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(handler, type: .screen, sampleHandlerQueue: writer.queue)
            if recordSystemAudio {
                try stream.addStreamOutput(handler, type: .audio, sampleHandlerQueue: writer.queue)
            }
            if recordMicrophone {
                try stream.addStreamOutput(handler, type: .microphone, sampleHandlerQueue: writer.queue)
            }

            try await stream.startCapture()

            self.stream = stream
            self.writer = writer
            self.handler = handler
            startDate = Date()
            state = .recording
        } catch {
            stream = nil
            writer = nil
            handler = nil
            state = .idle
            let ns = error as NSError
            if ns.domain == SCStreamErrorDomain, ns.code == SCStreamError.userDeclined.rawValue {
                needsScreenPermission = true
            }
            errorMessage = error.localizedDescription
        }
    }

    /// Channel count of the mic that will be recorded (1 for most mics, 2 for some USB mics).
    private func micChannelCount() -> Int {
        let device = selectedMicID.flatMap { AVCaptureDevice(uniqueID: $0) } ?? AVCaptureDevice.default(for: .audio)
        guard let desc = device?.activeFormat.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else { return 1 }
        return Int(asbd.mChannelsPerFrame)
    }

    func stop() async {
        guard state == .recording, let stream else { return }
        state = .saving
        try? await stream.stopCapture()
        await finalize()
    }

    // Close the raw file, then mix computer + mic audio into one track and save as MP4.
    private func finalize() async {
        state = .saving
        stream = nil
        handler = nil
        guard let writer else { state = .idle; return }
        self.writer = nil

        let dest = Self.makeOutputURL()
        let mix = MixSettings(priority: priority, duckWhileTalking: duckWhileTalking)
        do {
            try await writer.finish()
            try await Exporter.mixdown(from: writer.url, to: dest, mix: mix)
            try? FileManager.default.removeItem(at: writer.url)
            lastSavedURL = dest
        } catch {
            // Keep the raw file so nothing is lost.
            let fallback = dest.deletingPathExtension().appendingPathExtension("mov")
            try? FileManager.default.moveItem(at: writer.url, to: fallback)
            lastSavedURL = FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
            errorMessage = error.localizedDescription
        }
        startDate = nil
        state = .idle
    }

    private static func makeOutputURL() -> URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first!
        let folder = movies.appendingPathComponent("Screen Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return folder.appendingPathComponent("Recording \(f.string(from: Date())).mp4")
    }

    fileprivate func streamStopped() {
        guard state == .recording else { return }
        // e.g. the user clicked "Stop" in the system's screen-sharing menu.
        Task { await finalize() }
    }
}

extension Recorder: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.streamStopped() }
    }
}

final class StreamHandler: NSObject, SCStreamOutput {
    let writer: CaptureWriter
    init(writer: CaptureWriter) { self.writer = writer }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            // Skip "idle" frames (nothing changed on screen) which carry no image.
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: raw) == .complete else { return }
            writer.appendVideo(sampleBuffer)
        case .audio:
            writer.appendAudio(sampleBuffer, isMic: false)
        case .microphone:
            writer.appendAudio(sampleBuffer, isMic: true)
        @unknown default:
            break
        }
    }
}
