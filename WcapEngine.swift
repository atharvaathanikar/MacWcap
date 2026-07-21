import Foundation
import ScreenCaptureKit
import AVFoundation
import AppKit
import QuartzCore
import VideoToolbox
import CoreAudio
import os

// MARK: - Core Domain Models

enum OutputContainerFormat: String, CaseIterable, Identifiable, Sendable {
    case mp4 = "Standard MP4 (.mp4)"
    case fragmentedMp4 = "Fragmented MP4 (.mp4)"
    case mov = "QuickTime (.mov)"
    
    var id: String { rawValue }
    
    var fileExtension: String {
        switch self {
        case .mp4, .fragmentedMp4: return "mp4"
        case .mov: return "mov"
        }
    }
    
    var avFileType: AVFileType {
        switch self {
        case .mp4, .fragmentedMp4: return .mp4
        case .mov: return .mov
        }
    }
}

enum AudioCaptureMode: String, CaseIterable, Identifiable, Sendable {
    case allSystem = "All System & App Audio"
    case appOnly = "Only Frontmost App Audio"
    
    var id: String { rawValue }
}

struct WcapConfiguration: Sendable {
    var fps: Int = 120 {
        didSet { fps = Self.clampFPS(fps) }
    }
    
    var videoCodec: AVVideoCodecType = .hevc
    var audioCodec: AudioFormatID = kAudioFormatMPEG4AAC
    
    var audioBitrate: Int = 192_000 {
        didSet { audioBitrate = Self.clampAudioBitrate(audioBitrate) }
    }
    
    var audioMode: AudioCaptureMode = .allSystem
    var containerFormat: OutputContainerFormat = .fragmentedMp4
    var enable10BitColor: Bool = true
    var showCursor: Bool = true
    var captureAudio: Bool = true
    var autoOpenFile: Bool = true
    var revealInFinder: Bool = true
    var maxDurationSeconds: Double = 0
    var maxFileSizeBytes: Int64 = 0
    var maxWidthCap: Int = 0 
    var maxHeightCap: Int = 0
    var outputDirectory: URL
    
    init(
        fps: Int = 120,
        videoCodec: AVVideoCodecType = .hevc,
        audioCodec: AudioFormatID = kAudioFormatMPEG4AAC,
        audioBitrate: Int = 192_000,
        audioMode: AudioCaptureMode = .allSystem,
        containerFormat: OutputContainerFormat = .fragmentedMp4,
        enable10BitColor: Bool = true,
        showCursor: Bool = true,
        captureAudio: Bool = true,
        autoOpenFile: Bool = true,
        revealInFinder: Bool = true,
        maxDurationSeconds: Double = 0,
        maxFileSizeBytes: Int64 = 0,
        maxWidthCap: Int = 0,
        maxHeightCap: Int = 0,
        outputDirectory: URL? = nil
    ) {
        self.fps = Self.clampFPS(fps)
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.audioBitrate = Self.clampAudioBitrate(audioBitrate)
        self.audioMode = audioMode
        self.containerFormat = containerFormat
        self.enable10BitColor = enable10BitColor
        self.showCursor = showCursor
        self.captureAudio = captureAudio
        self.autoOpenFile = autoOpenFile
        self.revealInFinder = revealInFinder
        self.maxDurationSeconds = maxDurationSeconds
        self.maxFileSizeBytes = maxFileSizeBytes
        self.maxWidthCap = maxWidthCap
        self.maxHeightCap = maxHeightCap
        self.outputDirectory = outputDirectory ?? (
            FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first 
            ?? FileManager.default.temporaryDirectory
        )
    }

    private static func clampFPS(_ value: Int) -> Int {
        return min(max(value, 1), 240)
    }

    private static func clampAudioBitrate(_ value: Int) -> Int {
        let validRates = [64_000, 96_000, 128_000, 160_000, 192_000, 256_000, 320_000]
        return validRates.min(by: { abs($0 - value) < abs($1 - value) }) ?? 192_000
    }
}

// MARK: - Zero-Allocation Frame Complete Evaluator

private extension CMSampleBuffer {
    @inline(__always)
    var isSCKFrameComplete: Bool {
        guard let array = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false) else {
            return true
        }
        guard CFArrayGetCount(array) > 0 else { return true }
        
        let rawDict = CFArrayGetValueAtIndex(array, 0)
        let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
        
        var valuePtr: UnsafeRawPointer?
        let key = SCStreamFrameInfo.status.rawValue as CFString
        
        if CFDictionaryGetValueIfPresent(dict, Unmanaged.passUnretained(key).toOpaque(), &valuePtr),
           let rawVal = valuePtr {
            let number = unsafeBitCast(rawVal, to: CFNumber.self)
            var intVal: Int = 0
            if CFNumberGetValue(number, .intType, &intVal) {
                return intVal == SCFrameStatus.complete.rawValue
            }
        }
        return true
    }
}

// MARK: - Safe Thread Sync State using OSAllocatedUnfairLock

private final class SafeStreamState: Sendable {
    private struct State {
        var internalState: Int32 = 0 // 0: tracking, 1: started, 2: finished
        var startTimeNanos: Int64 = 0
        var totalBytesWritten: Int64 = 0
    }
    
    private let state = OSAllocatedUnfairLock(initialState: State())

    @inline(__always)
    func loadState() -> Int32 {
        state.withLock { $0.internalState }
    }

    @inline(__always)
    func forceFinishedState() {
        state.withLock { $0.internalState = 2 }
    }

    @inline(__always)
    func tryTransitionFromTrackingToStarted(startTime: Int64) -> Bool {
        state.withLock { s in
            if s.internalState == 0 {
                s.internalState = 1
                s.startTimeNanos = startTime
                return true
            }
            return false
        }
    }

    @inline(__always)
    func tryTransitionToFinished() -> Bool {
        state.withLock { s in
            if s.internalState != 2 {
                s.internalState = 2
                return true
            }
            return false
        }
    }

    @inline(__always)
    func getStartTimeNanos() -> Int64 {
        state.withLock { $0.startTimeNanos }
    }

    @inline(__always)
    func addBytes(_ count: Int64) {
        state.withLock { $0.totalBytesWritten += count }
    }

    @inline(__always)
    func getBytesWritten() -> Int64 {
        state.withLock { $0.totalBytesWritten }
    }
}

// MARK: - Thread-Safe Writer Container

private final class AtomicWriterContainer: Sendable {
    private let writerLock = OSAllocatedUnfairLock<StreamWriter?>(initialState: nil)

    @inline(__always)
    func set(_ writer: StreamWriter?) {
        writerLock.withLock { $0 = writer }
    }

    @inline(__always)
    func get() -> StreamWriter? {
        writerLock.withLock { $0 }
    }
}

// MARK: - Lock-Free Low-Latency StreamWriter

private final class StreamWriter: @unchecked Sendable {
    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let calculatedVideoBitrate: Int
    private let syncState = SafeStreamState()

    init(writer: AVAssetWriter, videoInput: AVAssetWriterInput, audioInput: AVAssetWriterInput?, calculatedVideoBitrate: Int) {
        self.assetWriter = writer
        self.videoInput = videoInput
        self.audioInput = audioInput
        self.calculatedVideoBitrate = calculatedVideoBitrate
    }

    @inline(__always)
    func getEstimatedBytesWritten() -> Int64 {
        return syncState.getBytesWritten()
    }

    @inline(__always)
    func append(_ sampleBuffer: CMSampleBuffer, type: SCStreamOutputType) {
        let currentStatus = syncState.loadState()
        if currentStatus == 2 { return }
        
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid && pts.flags.contains(.valid) else { return }

        if currentStatus == 0 {
            if type != .screen { return }
            let nanoTime = Int64(pts.seconds * 1_000_000_000)
            if syncState.tryTransitionFromTrackingToStarted(startTime: nanoTime) {
                assetWriter.startSession(atSourceTime: pts)
            }
        }

        if type == .audio {
            let startTimeNanos = syncState.getStartTimeNanos()
            let currentNanos = Int64(pts.seconds * 1_000_000_000)
            if currentNanos < startTimeNanos { return }
        }

        if assetWriter.status == .writing {
            if type == .screen {
                if videoInput.isReadyForMoreMediaData {
                    let frameDuration = sampleBuffer.duration.seconds
                    let durationToUse = frameDuration > 0 ? frameDuration : (1.0 / 120.0)
                    let estimatedVideoBytes = Int64(Double(calculatedVideoBitrate) * durationToUse / 8.0)
                    syncState.addBytes(estimatedVideoBytes > 0 ? estimatedVideoBytes : 0)
                    
                    videoInput.append(sampleBuffer)
                }
            } else if let audioInput = audioInput {
                if audioInput.isReadyForMoreMediaData {
                    let bytes = Int64(CMSampleBufferGetTotalSampleSize(sampleBuffer))
                    syncState.addBytes(bytes > 0 ? bytes : 0)
                    audioInput.append(sampleBuffer)
                }
            }
        }
    }

    func cancel() {
        syncState.forceFinishedState()
        if assetWriter.status == .writing || assetWriter.status == .unknown {
            assetWriter.cancelWriting()
        }
    }

    func finish() async {
        guard syncState.tryTransitionToFinished() else {
            if assetWriter.status == .writing || assetWriter.status == .unknown {
                assetWriter.cancelWriting()
            }
            return
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()

        if assetWriter.status == .writing {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                assetWriter.finishWriting {
                    continuation.resume()
                }
            }
        }
    }
}

// MARK: - Screen Capture Engine

@MainActor
final class WcapEngine: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    @Published var isRecording = false
    @Published var statusMessage = "Ready"
    @Published var config = WcapConfiguration()

    private var stream: SCStream?
    private var activeStreamConfig: SCStreamConfiguration?
    private let writerContainer = AtomicWriterContainer()

    private var recordingURL: URL?
    private var limitMonitorTask: Task<Void, Never>?
    private var recordStartTime: CFTimeInterval = 0
    private var isStopping = false

    private let captureQueue = DispatchQueue(
        label: "com.wcap.engine.capture",
        qos: .userInteractive,
        attributes: [],
        autoreleaseFrequency: .workItem
    )

    func updateLiveStreamConfiguration() async {
        guard isRecording, let stream = stream, let streamConfig = activeStreamConfig else { return }
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: Int32(config.fps))
        try? await stream.updateConfiguration(streamConfig)
    }

    func start(targetDisplay: SCDisplay? = nil, targetWindow: SCWindow? = nil, cropRect: CGRect? = nil) async {
        guard !isRecording && !isStopping else { return }

        do {
            let shareable = try await SCShareableContent.current
            
            let activeDisplay: SCDisplay
            if let window = targetWindow,
               let matched = shareable.displays.first(where: { $0.frame.intersects(window.frame) }) {
                activeDisplay = matched
            } else if let display = targetDisplay ?? shareable.displays.first {
                activeDisplay = display
            } else {
                self.statusMessage = "Error: No displays available"
                return
            }

            let currentAppPID = ProcessInfo.processInfo.processIdentifier
            let ownSCApp = shareable.applications.first(where: { $0.processID == currentAppPID })
            let excludedApps: [SCRunningApplication] = ownSCApp != nil ? [ownSCApp!] : []

            let targetFrontApp = NSWorkspace.shared.runningApplications.first(where: { 
                $0.isActive && $0.processIdentifier != currentAppPID 
            })

            let filter: SCContentFilter
            if config.audioMode == .appOnly, let frontApp = targetFrontApp,
               let scApp = shareable.applications.first(where: { $0.processID == frontApp.processIdentifier }) {
                filter = SCContentFilter(display: activeDisplay, including: [scApp], exceptingWindows: [])
            } else if let window = targetWindow {
                filter = SCContentFilter(desktopIndependentWindow: window)
            } else {
                filter = SCContentFilter(display: activeDisplay, excludingApplications: excludedApps, exceptingWindows: [])
            }

            let displayScale = activeDisplay.frame.width > 0 ? Double(activeDisplay.width) / Double(activeDisplay.frame.width) : 1.0

            var targetWidth: Int = activeDisplay.width
            var targetHeight: Int = activeDisplay.height

            if let window = targetWindow {
                targetWidth = Int(Double(window.frame.width) * displayScale)
                targetHeight = Int(Double(window.frame.height) * displayScale)
            }

            let streamConfig = SCStreamConfiguration()

            if let crop = cropRect {
                targetWidth = Int(Double(crop.width) * displayScale)
                targetHeight = Int(Double(crop.height) * displayScale)
                streamConfig.sourceRect = crop
            }

            var scale = 1.0
            if config.maxWidthCap > 0 && targetWidth > config.maxWidthCap {
                scale = min(scale, Double(config.maxWidthCap) / Double(targetWidth))
            }
            if config.maxHeightCap > 0 && targetHeight > config.maxHeightCap {
                scale = min(scale, Double(config.maxHeightCap) / Double(targetHeight))
            }

            if scale < 1.0 {
                targetWidth = Int(Double(targetWidth) * scale)
                targetHeight = Int(Double(targetHeight) * scale)
            }

            // Strict alignment to 16-byte boundaries for video hardware macroblocks
            targetWidth = max(64, targetWidth) & ~15
            targetHeight = max(64, targetHeight) & ~15

            let selectedCodec: AVVideoCodecType = config.enable10BitColor ? .hevc : config.videoCodec
            
            let pixelFormat = config.enable10BitColor 
                ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange 
                : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

            streamConfig.width = targetWidth
            streamConfig.height = targetHeight
            streamConfig.destinationRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
            streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: Int32(config.fps))
            
            // Optimal queue depth recommended by Apple ScreenCaptureKit performance guidelines
            streamConfig.queueDepth = 8
            streamConfig.showsCursor = config.showCursor
            streamConfig.pixelFormat = pixelFormat
            
            if config.captureAudio {
                streamConfig.capturesAudio = true
                streamConfig.excludesCurrentProcessAudio = true
            } else {
                streamConfig.capturesAudio = false
            }

            self.activeStreamConfig = streamConfig

            let fileName = "wcap_\(Int(Date().timeIntervalSince1970)).\(config.containerFormat.fileExtension)"
            let outputURL = config.outputDirectory.appendingPathComponent(fileName)
            
            if FileManager.default.fileExists(atPath: outputURL.path) {
                try? FileManager.default.removeItem(at: outputURL)
            }
            self.recordingURL = outputURL

            let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: config.containerFormat.avFileType)
            
            if config.containerFormat == .fragmentedMp4 {
                let fragmentDuration = (config.maxFileSizeBytes > 0) ? 0.5 : 2.0
                assetWriter.movieFragmentInterval = CMTime(seconds: fragmentDuration, preferredTimescale: 600)
            }

            let baseMultiplier = config.enable10BitColor ? 0.12 : 0.08
            let fpsScaling = Double(config.fps) / 60.0
            let pixelCount = Double(targetWidth) * Double(targetHeight)
            let rawBitrate = Int(pixelCount * 60.0 * fpsScaling * baseMultiplier)
            let calculatedBitrate = min(max(rawBitrate, 5_000_000), 800_000_000)

            var compressionProperties: [String: Any] = [
                AVVideoAverageBitRateKey: NSNumber(value: calculatedBitrate),
                AVVideoMaxKeyFrameIntervalDurationKey: NSNumber(value: 1.0),
                AVVideoAllowFrameReorderingKey: kCFBooleanFalse as Any,
                kVTCompressionPropertyKey_RealTime as String: kCFBooleanTrue as Any,
                kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String: kCFBooleanTrue as Any,
                kVTCompressionPropertyKey_ExpectedFrameRate as String: NSNumber(value: config.fps)
            ]

            var colorProperties: [String: Any] = [:]
            if config.enable10BitColor {
                colorProperties[AVVideoColorPrimariesKey] = AVVideoColorPrimaries_ITU_R_2020
                colorProperties[AVVideoTransferFunctionKey] = AVVideoTransferFunction_ITU_R_2100_HLG
                colorProperties[AVVideoYCbCrMatrixKey] = AVVideoYCbCrMatrix_ITU_R_2020
                compressionProperties[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
            } else {
                colorProperties[AVVideoColorPrimariesKey] = AVVideoColorPrimaries_ITU_R_709_2
                colorProperties[AVVideoTransferFunctionKey] = AVVideoTransferFunction_ITU_R_709_2
                colorProperties[AVVideoYCbCrMatrixKey] = AVVideoYCbCrMatrix_ITU_R_709_2
            }

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: selectedCodec.rawValue,
                AVVideoWidthKey: NSNumber(value: targetWidth),
                AVVideoHeightKey: NSNumber(value: targetHeight),
                AVVideoCompressionPropertiesKey: compressionProperties,
                AVVideoColorPropertiesKey: colorProperties
            ]

            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            
            guard assetWriter.canAdd(vInput) else {
                self.statusMessage = "Error: Cannot add video input"
                return
            }
            assetWriter.add(vInput)

            var aInput: AVAssetWriterInput? = nil
            if streamConfig.capturesAudio {
                var channelLayout = AudioChannelLayout()
                channelLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
                let channelLayoutData = Data(bytes: &channelLayout, count: MemoryLayout<AudioChannelLayout>.size)

                let audioSettings: [String: Any] = [
                    AVFormatIDKey: NSNumber(value: config.audioCodec),
                    AVSampleRateKey: NSNumber(value: 48_000),
                    AVNumberOfChannelsKey: NSNumber(value: 2),
                    AVEncoderBitRateKey: NSNumber(value: config.audioBitrate),
                    AVChannelLayoutKey: channelLayoutData
                ]
                let audioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                audioIn.expectsMediaDataInRealTime = true
                if assetWriter.canAdd(audioIn) {
                    assetWriter.add(audioIn)
                    aInput = audioIn
                }
            }

            guard assetWriter.startWriting() else {
                self.statusMessage = "Writer Error: \(assetWriter.error?.localizedDescription ?? "Unknown")"
                return
            }

            let writer = StreamWriter(writer: assetWriter, videoInput: vInput, audioInput: aInput, calculatedVideoBitrate: calculatedBitrate)
            writerContainer.set(writer)

            let scStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            if streamConfig.capturesAudio {
                try? scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: captureQueue)
            }

            do {
                try await scStream.startCapture()
            } catch {
                writer.cancel()
                writerContainer.set(nil)
                throw error
            }

            self.stream = scStream
            self.recordStartTime = CACurrentMediaTime()
            self.isRecording = true
            self.statusMessage = "Recording (\(targetWidth)x\(targetHeight) @ \(config.fps) FPS)..."
            self.startLimitMonitor()

        } catch {
            self.isRecording = false
            self.statusMessage = "Error: \(error.localizedDescription)"
        }
    }

    func stop() async {
        guard isRecording && !isStopping else { return }
        isStopping = true
        
        defer { isStopping = false }
        
        isRecording = false
        stopLimitMonitor()
        statusMessage = "Finalizing..."

        let activeStream = self.stream
        self.stream = nil
        self.activeStreamConfig = nil
        
        if let activeStream {
            try? await activeStream.stopCapture()
        }

        let currentWriter = writerContainer.get()
        writerContainer.set(nil)

        let url = self.recordingURL
        let autoOpen = config.autoOpenFile
        let reveal = config.revealInFinder

        if let currentWriter {
            await currentWriter.finish()

            if let url = url {
                if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                if autoOpen { NSWorkspace.shared.open(url) }
            }
        }

        statusMessage = "Saved"
    }

    // MARK: - SCStreamOutput Compliance

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        if type == .screen && !sampleBuffer.isSCKFrameComplete { return }

        if let writer = writerContainer.get() {
            writer.append(sampleBuffer, type: type)
        }
    }

    // MARK: - SCStreamDelegate Compliance 
    
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let errorMessage = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self = self, self.isRecording && !self.isStopping else { return }
            self.statusMessage = "Stream Stopped: \(errorMessage)"
            await self.stop()
        }
    }

    // MARK: - Private Helpers

    private func startLimitMonitor() {
        stopLimitMonitor()

        let maxDuration = config.maxDurationSeconds
        let maxFileSize = config.maxFileSizeBytes
        let startTime = self.recordStartTime

        guard maxDuration > 0 || maxFileSize > 0 else { return }

        limitMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self = self, self.isRecording else { break }

                let elapsed = CACurrentMediaTime() - startTime
                var shouldStop = (maxDuration > 0 && elapsed >= maxDuration)

                if !shouldStop && maxFileSize > 0, let writer = self.writerContainer.get() {
                    if writer.getEstimatedBytesWritten() >= maxFileSize {
                        shouldStop = true
                    }
                }

                if shouldStop {
                    self.stopLimitMonitor()
                    await self.stop()
                    break
                }
            }
        }
    }

    private func stopLimitMonitor() {
        limitMonitorTask?.cancel()
        limitMonitorTask = nil
    }
}