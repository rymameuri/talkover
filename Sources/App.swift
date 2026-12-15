import SwiftUI
import AppKit
import ScreenCaptureKit
import AVFoundation

// MARK: - App

@main
struct TalkoverApp: App {
    @StateObject private var recorder = Recorder()

    var body: some Scene {
        Window("Talkover", id: "main") {
            ContentView()
                .environmentObject(recorder)
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuBarContent()
                .environmentObject(recorder)
        } label: {
            Image(systemName: recorder.state == .recording ? "record.circle.fill" : "record.circle")
        }
    }
}

// MARK: - README screenshot
// `open Talkover.app --args --snapshot /path/to/screenshot.png` saves a PNG of the main window and quits.

enum Snapshot {
    static var requestedPath: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @MainActor
    static func captureMainWindow(to path: String) async {
        do {
            // Put the window on the sharpest (Retina) screen so the PNG is 2×.
            if let nsWindow = NSApp.windows.first(where: { $0.title == "Talkover" }),
               let screen = NSScreen.screens.max(by: { $0.backingScaleFactor < $1.backingScaleFactor }) {
                let f = screen.visibleFrame
                nsWindow.setFrameOrigin(NSPoint(x: f.midX - nsWindow.frame.width / 2, y: f.midY - nsWindow.frame.height / 2))
                nsWindow.makeKeyAndOrderFront(nil)
            }
            // Capture the window in its active (colored) state.
            for _ in 0..<20 where !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
                try await Task.sleep(for: .milliseconds(150))
            }
            try await Task.sleep(for: .seconds(1.5))   // let the window settle
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let pid = ProcessInfo.processInfo.processIdentifier
            guard let window = content.windows.first(where: { $0.owningApplication?.processID == pid && $0.title == "Talkover" }) else {
                throw RecorderError.export("main window not found")
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            config.ignoreShadowsSingleWindow = false
            config.showsCursor = false
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(filter.contentRect.width * scale)
            config.height = Int(filter.contentRect.height * scale)
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
            try png.write(to: URL(fileURLWithPath: path))
            print("Saved \(path) (\(image.width)×\(image.height))")
        } catch {
            FileHandle.standardError.write("Snapshot failed: \(error.localizedDescription)\n".data(using: .utf8)!)
        }
        NSApp.terminate(nil)
    }
}

// MARK: - UI

struct ContentView: View {
    @EnvironmentObject var r: Recorder

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Form {
                Section {
                    Picker("Screen", selection: $r.selectedDisplayID) {
                        ForEach(r.displays, id: \.displayID) { d in
                            Text(r.displayName(d)).tag(Optional(d.displayID))
                        }
                    }
                    Toggle("Record computer audio", isOn: $r.recordSystemAudio)
                    Toggle("Record microphone", isOn: $r.recordMicrophone)
                    Picker("Microphone", selection: $r.selectedMicID) {
                        Text("System default").tag(String?.none)
                        ForEach(r.microphones, id: \.uniqueID) { mic in
                            Text(mic.localizedName).tag(Optional(mic.uniqueID))
                        }
                    }
                    .disabled(!r.recordMicrophone)
                    Toggle("Hide this app from the recording", isOn: $r.hideSelf)
                }
                .disabled(r.state != .idle)

                Section {
                    Picker("Prioritize", selection: $r.priority) {
                        ForEach(AudioPriority.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(r.priority.hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("Turn computer audio down while I talk", isOn: $r.duckWhileTalking)
                }
                .disabled(!(r.recordSystemAudio && r.recordMicrophone) || r.state == .saving)
            }

            RecordButton()

            if r.needsScreenPermission {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Screen Recording permission is needed. Turn on Talkover in System Settings, then quit and reopen this app.")
                        .font(.callout)
                    Button("Open Privacy Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                    }
                }
            }

            if let err = r.errorMessage {
                Text(err).font(.callout).foregroundStyle(.red)
            }

            if let url = r.lastSavedURL, r.state == .idle {
                HStack {
                    Text("Saved: \(url.lastPathComponent)")
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Open") { NSWorkspace.shared.open(url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        }
        .padding(20)
        .frame(width: 440)
        .task {
            await r.refresh()
            if let path = Snapshot.requestedPath { await Snapshot.captureMainWindow(to: path) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if r.state == .idle { Task { await r.refresh() } }
        }
    }
}

struct RecordButton: View {
    @EnvironmentObject var r: Recorder

    var body: some View {
        Button(action: r.toggle) {
            HStack(spacing: 8) {
                Image(systemName: r.state == .recording ? "stop.fill" : "record.circle")
                switch r.state {
                case .idle: Text("Start Recording")
                case .starting: Text("Starting…")
                case .saving: Text("Saving…")
                case .recording:
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text("Stop  \(elapsed(at: ctx.date))").monospacedDigit()
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .controlSize(.large)
        .buttonStyle(.borderedProminent)
        .tint(r.state == .recording ? .gray : .red)
        .disabled(r.state == .starting || r.state == .saving)
        .keyboardShortcut("r", modifiers: [.command, .shift])
    }

    private func elapsed(at date: Date) -> String {
        let s = Int(date.timeIntervalSince(r.startDate ?? date))
        return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
}

struct MenuBarContent: View {
    @EnvironmentObject var r: Recorder
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        switch r.state {
        case .idle: Button("Start Recording") { r.toggle() }
        case .recording: Button("Stop Recording") { r.toggle() }
        case .starting: Text("Starting…")
        case .saving: Text("Saving…")
        }
        Divider()
        Picker("Prioritize", selection: $r.priority) {
            ForEach(AudioPriority.allCases) { Text($0.label).tag($0) }
        }
        Divider()
        Button("Show Window") {
            openWindow(id: "main")
            NSApp.activate()
        }
        if let url = r.lastSavedURL {
            Button("Show Last Recording") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
    }
}
