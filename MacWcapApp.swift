import SwiftUI
import AppKit
import Carbon
import ScreenCaptureKit
import AVFoundation

// MARK: - Preferences Window Controller
@MainActor
final class PreferencesWindowController: Sendable {
    static let shared = PreferencesWindowController()
    private var window: NSWindow?

    private init() {}

    func show(engine: WcapEngine) {
        if window == nil {
            let settingsView = SettingsContentView(engine: engine)
            let hostingController = NSHostingController(rootView: settingsView)
            
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 600),
                styleMask: [.titled, .closable, .resizable],
                backing: NSWindow.BackingStoreType.buffered,
                defer: false
            )
            win.center()
            win.title = "MacWcap Preferences"
            win.contentViewController = hostingController
            win.isReleasedWhenClosed = false
            self.window = win
        }
        
        NSApplication.shared.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Expanded Preferences UI View
@MainActor
struct SettingsContentView: View {
    @ObservedObject var engine: WcapEngine

    private var currentScreenBounds: String {
        if let mainScreen = NSScreen.main {
            let width = Int(mainScreen.frame.width * mainScreen.backingScaleFactor)
            let height = Int(mainScreen.frame.height * mainScreen.backingScaleFactor)
            return "\(width) x \(height) px"
        }
        return "Auto-Detecting"
    }

    private func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Folder"
        
        if panel.runModal() == .OK, let selectedURL = panel.url {
            engine.config.outputDirectory = selectedURL
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                
                // --- Output & Post-Processing ---
                GroupBox(label: Text("Output Location & Behavior").font(.headline)) {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Container Format:", selection: $engine.config.containerFormat) {
                            ForEach(OutputContainerFormat.allCases) { format in
                                Text(format.rawValue).tag(format)
                            }
                        }
                        .pickerStyle(.menu)

                        HStack {
                            Text("Save Location:")
                            Spacer()
                            Text(engine.config.outputDirectory.lastPathComponent)
                                .foregroundColor(.secondary)
                                .bold()
                            Button("Choose...") {
                                chooseOutputDirectory()
                            }
                        }

                        Divider()

                        Toggle("Automatically Open Recording When Stopped", isOn: $engine.config.autoOpenFile)
                        Toggle("Reveal Saved File in Finder When Stopped", isOn: $engine.config.revealInFinder)
                    }
                    .padding(8)
                }

                // --- Video Settings Group ---
                GroupBox(label: Text("Video Encoding & Framerate").font(.headline)) {
                    VStack(alignment: .leading, spacing: 12) {
                        
                        VStack(alignment: .leading) {
                            HStack {
                                Text("Target Framerate:")
                                Spacer()
                                Text("\(engine.config.fps) FPS")
                                    .bold()
                                    .monospacedDigit()
                            }
                            
                            Slider(
                                value: Binding(
                                    get: { Double(engine.config.fps) },
                                    set: { newValue in
                                        engine.config.fps = Int(newValue)
                                        Task {
                                            await engine.updateLiveStreamConfiguration()
                                        }
                                    }
                                ),
                                in: 15...240,
                                step: 15
                            ) {
                                Text("FPS")
                            } minimumValueLabel: {
                                Text("15")
                            } maximumValueLabel: {
                                Text("240")
                            }
                        }
                        
                        Picker("Video Codec:", selection: $engine.config.videoCodec) {
                            Text("H.264 (Default - Fast)").tag(AVVideoCodecType.h264)
                            Text("HEVC / H.265 (High Efficiency)").tag(AVVideoCodecType.hevc)
                            Text("Apple ProRes 422 (Lossless)").tag(AVVideoCodecType.proRes422)
                        }
                        .pickerStyle(.menu)
                        
                        Toggle("Enable 10-Bit Color Space (Rec. 2020)", isOn: $engine.config.enable10BitColor)
                        Toggle("Show Mouse Cursor in Recording", isOn: $engine.config.showCursor)
                    }
                    .padding(8)
                }
                
                // --- Audio Settings Group ---
                GroupBox(label: Text("Audio Configuration").font(.headline)) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Capture Audio", isOn: $engine.config.captureAudio)
                        
                        if engine.config.captureAudio {
                            Picker("Audio Source Mode:", selection: $engine.config.audioMode) {
                                ForEach(AudioCaptureMode.allCases) { mode in
                                    Text(mode.rawValue).tag(mode)
                                }
                            }
                            .pickerStyle(.menu)

                            Picker("Audio Bitrate:", selection: $engine.config.audioBitrate) {
                                Text("64 kbps (Low)").tag(64000)
                                Text("128 kbps (Standard)").tag(128000)
                                Text("192 kbps (High Quality)").tag(192000)
                                Text("256 kbps (Ultra)").tag(256000)
                                Text("320 kbps (Studio Quality)").tag(320000)
                            }
                            .pickerStyle(.menu)

                            Picker("Audio Format:", selection: $engine.config.audioCodec) {
                                Text("AAC (Compressed)").tag(kAudioFormatMPEG4AAC)
                                Text("Apple Lossless (ALAC)").tag(kAudioFormatAppleLossless)
                            }
                            .pickerStyle(.menu)
                        }
                    }
                    .padding(8)
                }

                // --- Resolution Constraints ---
                GroupBox(label: Text("Resolution Constraints").font(.headline)) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Detected Main Display:")
                            Spacer()
                            Text(currentScreenBounds)
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                        }
                        
                        Divider()
                        
                        HStack {
                            Text("Max Width Cap (px):")
                            Spacer()
                            TextField("0 = Auto", value: $engine.config.maxWidthCap, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 120)
                        }
                        HStack {
                            Text("Max Height Cap (px):")
                            Spacer()
                            TextField("0 = Auto", value: $engine.config.maxHeightCap, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 120)
                        }
                    }
                    .padding(8)
                }

                // --- Auto-Stop Limits ---
                GroupBox(label: Text("Auto-Stop Limits").font(.headline)) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Limit Seconds (0 = Disabled):")
                            Spacer()
                            TextField("Seconds", value: $engine.config.maxDurationSeconds, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 100)
                        }
                        HStack {
                            Text("Limit Megabytes (0 = Disabled):")
                            Spacer()
                            TextField("MBs", value: Binding(
                                get: { Double(engine.config.maxFileSizeBytes / 1_048_576) },
                                set: { engine.config.maxFileSizeBytes = Int64($0 * 1_048_576) }
                            ), format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 100)
                        }
                    }
                    .padding(8)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 460, minHeight: 560)
    }
}

// MARK: - App Entry Point
@main
struct MacWcapApp: App {
    @StateObject private var engine = WcapEngine()

    init() {
        let args = CommandLine.arguments
        if args.contains("--cli") {
            let clArgs = args
            let isolatedEngine = self.engine
            Task { @MainActor [isolatedEngine] in
                if let fpsIndex = clArgs.firstIndex(of: "--fps"), fpsIndex + 1 < clArgs.count {
                    isolatedEngine.config.fps = Int(clArgs[fpsIndex + 1]) ?? 120
                }
                if let durIndex = clArgs.firstIndex(of: "--duration"), durIndex + 1 < clArgs.count {
                    isolatedEngine.config.maxDurationSeconds = Double(clArgs[durIndex + 1]) ?? 0
                }
                await isolatedEngine.start()
            }
        }
    }

    var body: some Scene {
        MenuBarExtra("MacWcap", systemImage: engine.isRecording ? "record.circle.fill" : "record.circle") {
            VStack(alignment: .leading, spacing: 6) {
                Text(engine.statusMessage).font(.caption).foregroundColor(.secondary)
                Divider()

                if !engine.isRecording {
                    Button("Record Current Monitor") {
                        Task { await engine.start() }
                    }
                    Button("Record Selected Region...") {
                        RegionSelectorWindow.present { crop in
                            Task { await engine.start(cropRect: crop) }
                        }
                    }
                    Button("Record Frontmost Window") {
                        Task {
                            let content = try? await SCShareableContent.current
                            if let win = content?.windows.first(where: { $0.isOnScreen && $0.owningApplication?.bundleIdentifier != Bundle.main.bundleIdentifier }) {
                                await engine.start(targetWindow: win)
                            }
                        }
                    }
                } else {
                    Button("Stop Recording") {
                        Task { await engine.stop() }
                    }
                }

                Divider()

                Button("Preferences...") {
                    PreferencesWindowController.shared.show(engine: engine)
                }

                Button("Quit") { 
                    NSApplication.shared.terminate(nil) 
                }
            }
            .padding(6)
            .onAppear { setupGlobalHotkeys() }
        }
    }

    @MainActor
    private func setupGlobalHotkeys() {
        _ = GlobalHotkeyManager(keyCode: UInt32(kVK_ANSI_6), modifiers: UInt32(cmdKey | shiftKey)) {
            Task { @MainActor in
                if engine.isRecording {
                    await engine.stop()
                } else {
                    await engine.start()
                }
            }
        }
    }
}