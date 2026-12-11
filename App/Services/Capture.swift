import AVFoundation
import AppKit
import Foundation
import OSLog
import ObjectiveC
import Ontology
import ScreenCaptureKit
import SwiftUI

private let log = Logger.service("capture")

final class CaptureService: NSObject, Service {
    static let shared = CaptureService()

    private var activePhotoDelegates: [UUID: PhotoCaptureDelegate] = [:]
    /// Asks the person before each capture. See `CaptureConfirmation`.
    private let confirmer: any OutboundConfirming

    init(confirmer: any OutboundConfirming = MacOutboundConfirmer()) {
        self.confirmer = confirmer
        super.init()
        log.debug("Initializing capture service")
    }

    var isActivated: Bool {
        get async {
            let cameraAuthorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            let microphoneAuthorized =
                AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            let screenRecordingAuthorized = CGPreflightScreenCaptureAccess()
            return cameraAuthorized || microphoneAuthorized || screenRecordingAuthorized
        }
    }

    func activate() async throws {
        try await requestPermission(for: .video)
        try await requestPermission(for: .audio)
        try await requestScreenRecordingPermission()
    }

    private func requestPermission(for mediaType: AVMediaType) async throws {
        let status = AVCaptureDevice.authorizationStatus(for: mediaType)
        let mediaName = mediaType == .video ? "Camera" : "Microphone"

        switch status {
        case .authorized:
            log.debug("\(mediaName) access already authorized")
            return
        case .denied, .restricted:
            log.error("\(mediaName) access denied")
            throw NSError(
                domain: "CaptureServiceError",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "\(mediaName) access denied"]
            )
        case .notDetermined:
            log.debug("Requesting \(mediaName) access")
            let granted = await AVCaptureDevice.requestAccess(for: mediaType)
            if !granted {
                throw NSError(
                    domain: "CaptureServiceError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "\(mediaName) access denied"]
                )
            }
        @unknown default:
            log.error("Unknown \(mediaName) authorization status")
            throw NSError(
                domain: "CaptureServiceError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unknown authorization status"]
            )
        }
    }

    private func requestScreenRecordingPermission() async throws {
        guard CGPreflightScreenCaptureAccess() else {
            // Request screen recording access
            guard CGRequestScreenCaptureAccess() else {
                throw NSError(
                    domain: "CaptureServiceError",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "Screen recording access denied"]
                )
            }
            return
        }
    }

    var tools: [Tool] {
        Tool(
            name: "capture_take_picture",
            description: "Take a picture with the device camera",
            inputSchema: .object(
                properties: [
                    "format": .string(
                        default: .string(ImageFormat.default.rawValue),
                        enum: ImageFormat.allCases.map { .string($0.rawValue) }
                    ),
                    "quality": .number(
                        description: "JPEG quality",
                        default: 0.8,
                        minimum: 0.0,
                        maximum: 1.0
                    ),
                    "preset": .string(
                        description: "Camera quality preset",
                        default: .string(SessionPreset.default.rawValue),
                        enum: SessionPreset.allCases.map { .string($0.rawValue) }
                    ),
                    "device": .string(
                        description: "Camera device type",
                        default: .string(CaptureDeviceType.default.rawValue),
                        enum: CaptureDeviceType.allCases.map { .string($0.rawValue) }
                    ),
                    "position": .string(
                        description: "Camera position",
                        default: .string(CaptureDevicePosition.default.rawValue),
                        enum: CaptureDevicePosition.allCases.map { .string($0.rawValue) }
                    ),
                    "flash": .string(
                        description: "Flash mode",
                        default: .string(FlashMode.default.rawValue),
                        enum: FlashMode.allCases.map { .string($0.rawValue) }
                    ),
                    "autoExposure": .boolean(
                        description: "Enable automatic exposure and light balancing",
                        default: true
                    ),
                    "autoFocus": .boolean(
                        description: "Enable automatic focus",
                        default: true
                    ),
                    "autoWhiteBalance": .boolean(
                        description: "Enable automatic white balance",
                        default: true
                    ),
                    "delay": .number(
                        description: "Delay before taking photo, in seconds",
                        default: 1,
                        minimum: 0,
                        maximum: 60
                    ),
                ],
                additionalProperties: false
            ),
            annotations: CaptureConfirmation.annotations(title: "Take Picture")
        ) { arguments in
            try await self.requestPermission(for: .video)

            let format =
                ImageFormat(
                    rawValue: arguments["format"]?.stringValue ?? ImageFormat.default.rawValue
                )
                ?? .jpeg
            let quality = arguments["quality"]?.doubleValue ?? 0.8
            let preset =
                SessionPreset(
                    rawValue: arguments["preset"]?.stringValue ?? SessionPreset.default.rawValue
                )
                ?? .photo
            let device =
                CaptureDeviceType(
                    rawValue: arguments["device"]?.stringValue ?? CaptureDeviceType.default.rawValue
                )
                ?? .builtInWideAngle
            let position =
                CaptureDevicePosition(
                    rawValue: arguments["position"]?.stringValue
                        ?? CaptureDevicePosition.default.rawValue
                ) ?? .unspecified
            let flash =
                FlashMode(rawValue: arguments["flash"]?.stringValue ?? FlashMode.default.rawValue)
                ?? .auto
            let autoExposure = arguments["autoExposure"]?.boolValue ?? true
            let autoFocus = arguments["autoFocus"]?.boolValue ?? true
            let autoWhiteBalance = arguments["autoWhiteBalance"]?.boolValue ?? true
            let rawDelay = arguments["delay"].flatMap { Double($0) } ?? 1.0
            guard rawDelay.isFinite, (0.0 ... 60.0).contains(rawDelay) else {
                throw NSError(
                    domain: "CaptureServiceError",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "delay must be between 0 and 60 seconds"]
                )
            }
            let delay = rawDelay
            try await self.confirmer.approve(
                CaptureConfirmation.picture(
                    camera: "\(device.rawValue), \(position.rawValue)",
                    delaySeconds: delay,
                    clientName: ToolCallContext.clientName
                )
            ) {}

            let captureSession = AVCaptureSession()
            captureSession.sessionPreset = preset.avPreset

            guard
                let camera = AVCaptureDevice.device(
                    for: device,
                    position: position,
                    mediaType: .video
                )
            else {
                throw NSError(
                    domain: "CaptureServiceError",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "No camera device found"]
                )
            }

            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }

            if autoExposure && camera.isExposureModeSupported(.autoExpose) {
                camera.exposureMode = .autoExpose
            }

            if autoFocus && camera.isFocusModeSupported(.autoFocus) {
                camera.focusMode = .autoFocus
            }

            if autoWhiteBalance && camera.isWhiteBalanceModeSupported(.autoWhiteBalance) {
                camera.whiteBalanceMode = .autoWhiteBalance
            }

            let videoInput = try AVCaptureDeviceInput(device: camera)
            guard captureSession.canAddInput(videoInput) else {
                throw NSError(
                    domain: "CaptureServiceError",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Cannot add video input"]
                )
            }
            captureSession.addInput(videoInput)

            let photoOutput = AVCapturePhotoOutput()
            guard captureSession.canAddOutput(photoOutput) else {
                throw NSError(
                    domain: "CaptureServiceError",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "Cannot add photo output"]
                )
            }
            captureSession.addOutput(photoOutput)

            final class CaptureCancelBox: @unchecked Sendable {
                private let lock = NSLock()
                private var cancelled = false
                private var onCancelAction: (@Sendable () -> Void)?

                func register(_ action: @escaping @Sendable () -> Void) -> Bool {
                    let alreadyCancelled = lock.withLock { () -> Bool in
                        if cancelled { return true }
                        onCancelAction = action
                        return false
                    }
                    return !alreadyCancelled
                }

                func cancel() {
                    let action = lock.withLock { () -> (@Sendable () -> Void)? in
                        cancelled = true
                        let a = onCancelAction
                        onCancelAction = nil
                        return a
                    }
                    action?()
                }
            }
            let cancelBox = CaptureCancelBox()

            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let delegateID = UUID()
                    let resumeGate = ResumeGate()
                    let resumeOnce: @Sendable (Result<Value, Error>, (@Sendable () async -> Void)?) async -> Void = {
                        result,
                        cleanup in
                        guard await resumeGate.shouldResume() else { return }
                        if let cleanup = cleanup {
                            await cleanup()
                        }
                        continuation.resume(with: result)
                    }

                    final class CaptureTaskBox: @unchecked Sendable {
                        private let lock = NSLock()
                        private var task: Task<Void, Never>?
                        func set(_ task: Task<Void, Never>) { lock.withLock { self.task = task } }
                        func cancel() { lock.withLock { task }?.cancel() }
                    }
                    let captureTaskBox = CaptureTaskBox()
                    let timeoutTask = Task {
                        try await Task.sleep(for: .seconds(delay + 10))
                        await resumeOnce(
                            .failure(
                                NSError(
                                    domain: "CaptureServiceError",
                                    code: 9,
                                    userInfo: [NSLocalizedDescriptionKey: "Camera capture timeout"]
                                )
                            ),
                            {
                                await MainActor.run {
                                    captureTaskBox.cancel()
                                    captureSession.stopRunning()
                                    self.activePhotoDelegates.removeValue(forKey: delegateID)
                                }
                            }
                        )
                    }

                    guard
                        cancelBox.register({
                            timeoutTask.cancel()
                            captureTaskBox.cancel()
                            Task {
                                await resumeOnce(
                                    .failure(CancellationError()),
                                    {
                                        await MainActor.run {
                                            captureSession.stopRunning()
                                            self.activePhotoDelegates.removeValue(forKey: delegateID)
                                        }
                                    }
                                )
                            }
                        })
                    else {
                        timeoutTask.cancel()
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    captureSession.startRunning()

                    captureTaskBox.set(
                        Task { @MainActor in
                            do {
                                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                            } catch {
                                timeoutTask.cancel()
                                captureSession.stopRunning()
                                self.activePhotoDelegates.removeValue(forKey: delegateID)
                                await resumeOnce(.failure(error), nil)
                                return
                            }
                            guard !Task.isCancelled else {
                                timeoutTask.cancel()
                                captureSession.stopRunning()
                                self.activePhotoDelegates.removeValue(forKey: delegateID)
                                return
                            }

                            let settings = AVCapturePhotoSettings()
                            if photoOutput.supportedFlashModes.contains(flash.avFlashMode) {
                                settings.flashMode = flash.avFlashMode
                            }

                            let delegate = PhotoCaptureDelegate(
                                format: format,
                                quality: quality,
                                completion: { [weak self = self] result in
                                    Task { @MainActor in
                                        timeoutTask.cancel()
                                        captureSession.stopRunning()
                                        self?.activePhotoDelegates.removeValue(forKey: delegateID)
                                        await resumeOnce(result, nil)
                                    }
                                }
                            )

                            self.activePhotoDelegates[delegateID] = delegate
                            photoOutput.capturePhoto(with: settings, delegate: delegate)
                        }
                    )
                }
            } onCancel: {
                cancelBox.cancel()
            }
        }

        Tool(
            name: "capture_record_audio",
            description: "Record audio with the device microphone",
            inputSchema: .object(
                properties: [
                    "format": .string(
                        default: .string(AudioFormat.default.rawValue),
                        enum: AudioFormat.allCases.map { .string($0.rawValue) }
                    ),
                    "duration": .number(
                        description: "Recording duration in seconds",
                        default: 10,
                        minimum: 1,
                        maximum: 300
                    ),
                    "quality": .string(
                        description: "Audio quality",
                        default: "medium",
                        enum: ["low", "medium", "high"]
                    ),
                ],
                additionalProperties: false
            ),
            annotations: CaptureConfirmation.annotations(title: "Record Audio")
        ) { arguments in
            try await self.requestPermission(for: .audio)

            let format =
                AudioFormat(
                    rawValue: arguments["format"]?.stringValue ?? AudioFormat.default.rawValue
                )
                ?? .mp4
            let rawDuration = arguments["duration"].flatMap { Double($0) } ?? 10.0
            guard rawDuration.isFinite, (1.0 ... 300.0).contains(rawDuration) else {
                throw NSError(
                    domain: "CaptureServiceError",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "duration must be between 1 and 300 seconds"]
                )
            }
            let duration = rawDuration
            let quality = arguments["quality"]?.stringValue ?? "medium"
            try await self.confirmer.approve(
                CaptureConfirmation.audio(durationSeconds: duration, clientName: ToolCallContext.clientName)
            ) {}

            let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(format.fileExtension)

            let settings: [String: Any] = {
                switch quality {
                case "low":
                    return [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 22050,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderAudioQualityKey: AVAudioQuality.low.rawValue,
                    ]
                case "high":
                    return [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 2,
                        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                    ]
                default:  // medium
                    return [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 44100,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
                    ]
                }
            }()

            defer {
                try? FileManager.default.removeItem(at: tempURL)
            }

            let recorder = try AVAudioRecorder(url: tempURL, settings: settings)
            guard recorder.record(forDuration: duration) else {
                throw NSError(
                    domain: "CaptureServiceError",
                    code: 11,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to start audio recording"]
                )
            }
            defer { recorder.stop() }
            try await Task.sleep(for: .seconds(duration + 0.5))
            recorder.stop()
            let audioData = try Data(contentsOf: tempURL)
            return Value.data(mimeType: format.mimeType, audioData)
        }

        Tool(
            name: "capture_take_screenshot",
            description: "Take a screenshot of the screen, window, or application",
            inputSchema: .object(
                properties: [
                    "contentType": .string(
                        description: "Type of content to capture",
                        default: .string(ScreenCaptureContentType.default.rawValue),
                        enum: ScreenCaptureContentType.allCases.map { .string($0.rawValue) }
                    ),
                    "format": .string(
                        default: .string(ScreenshotFormat.default.rawValue),
                        enum: ScreenshotFormat.allCases.map { .string($0.rawValue) }
                    ),
                    "quality": .string(
                        description: "Screenshot quality and resolution",
                        default: .string(ScreenCaptureQuality.default.rawValue),
                        enum: ScreenCaptureQuality.allCases.map { .string($0.rawValue) }
                    ),
                    "displayId": .number(
                        description: "Display ID for display capture (optional)",
                        minimum: 0
                    ),
                    "windowId": .number(
                        description: "Window ID for window capture (optional)",
                        minimum: 0
                    ),
                    "bundleId": .string(
                        description: "Bundle ID for application capture (optional)"
                    ),
                    "includesCursor": .boolean(
                        description: "Include cursor in screenshot",
                        default: true
                    ),
                ],
                additionalProperties: false
            ),
            annotations: CaptureConfirmation.annotations(title: "Take Screenshot")
        ) { arguments in
            try await self.requestScreenRecordingPermission()

            let contentType =
                ScreenCaptureContentType(
                    rawValue: arguments["contentType"]?.stringValue
                        ?? ScreenCaptureContentType.default.rawValue
                ) ?? .display
            let format =
                ScreenshotFormat(
                    rawValue: arguments["format"]?.stringValue ?? ScreenshotFormat.default.rawValue
                ) ?? .png
            let quality =
                ScreenCaptureQuality(
                    rawValue: arguments["quality"]?.stringValue
                        ?? ScreenCaptureQuality.default.rawValue
                ) ?? .medium
            let includesCursor = arguments["includesCursor"]?.boolValue ?? true

            let displayId: CGDirectDisplayID?
            if let rawDisplay = arguments["displayId"]?.intValue {
                guard let id = UInt32(exactly: rawDisplay) else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 10,
                        userInfo: [NSLocalizedDescriptionKey: "displayId must be an unsigned 32-bit integer"]
                    )
                }
                displayId = id
            } else {
                displayId = nil
            }
            let windowId: CGWindowID?
            if let rawWindow = arguments["windowId"]?.intValue {
                guard let id = UInt32(exactly: rawWindow) else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 10,
                        userInfo: [NSLocalizedDescriptionKey: "windowId must be an unsigned 32-bit integer"]
                    )
                }
                windowId = id
            } else {
                windowId = nil
            }
            let bundleId = arguments["bundleId"]?.stringValue

            // Get available content
            let availableContent = try await SCShareableContent.getAvailableContent()

            // Create content filter based on content type
            let contentFilter: SCContentFilter
            let target: String
            let sourceSize: CGSize
            switch contentType {
            case .display:
                let display: SCDisplay
                if let displayId = displayId {
                    guard
                        let selectedDisplay = availableContent.displays.first(where: {
                            $0.displayID == displayId
                        })
                    else {
                        throw NSError(
                            domain: "CaptureServiceError",
                            code: 20,
                            userInfo: [NSLocalizedDescriptionKey: "Display not found"]
                        )
                    }
                    display = selectedDisplay
                } else {
                    guard let mainDisplay = availableContent.displays.first else {
                        throw NSError(
                            domain: "CaptureServiceError",
                            code: 21,
                            userInfo: [NSLocalizedDescriptionKey: "No displays available"]
                        )
                    }
                    display = mainDisplay
                }
                contentFilter = SCContentFilter(display: display, excludingWindows: [])
                sourceSize = CGSize(width: display.width, height: display.height)
                target = "The whole screen of display \(display.displayID)"

            case .window:
                guard let windowId = windowId else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 22,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Window ID required for window capture"
                        ]
                    )
                }
                guard
                    let window = availableContent.windows.first(where: { $0.windowID == windowId })
                else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 23,
                        userInfo: [NSLocalizedDescriptionKey: "Window not found"]
                    )
                }
                contentFilter = SCContentFilter(desktopIndependentWindow: window)
                sourceSize = window.frame.size
                let owner = window.owningApplication?.applicationName ?? "an unknown app"
                target = "The window \"\(window.title ?? "")\" of \(owner)"

            case .application:
                guard let bundleId = bundleId else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 24,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Bundle ID required for application capture"
                        ]
                    )
                }
                guard
                    let application = availableContent.applications.first(where: {
                        $0.bundleIdentifier == bundleId
                    })
                else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 25,
                        userInfo: [NSLocalizedDescriptionKey: "Application not found"]
                    )
                }
                let appWindows = availableContent.windows.filter {
                    $0.owningApplication == application
                }
                guard let firstDisplay = availableContent.displays.first else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 26,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "No displays available for application capture"
                        ]
                    )
                }
                contentFilter = SCContentFilter(
                    display: firstDisplay,
                    including: appWindows
                )
                sourceSize = CGSize(width: firstDisplay.width, height: firstDisplay.height)
                target = "Every window of \(application.applicationName) (\(bundleId))"
            }
            try await self.confirmer.approve(
                CaptureConfirmation.screenshot(target: target, clientName: ToolCallContext.clientName)
            ) {}

            // Create stream configuration
            let streamConfiguration = SCStreamConfiguration()
            streamConfiguration.capturesAudio = false
            streamConfiguration.showsCursor = includesCursor
            streamConfiguration.scalesToFit = true
            streamConfiguration.pixelFormat = kCVPixelFormatType_32BGRA

            // Apply quality settings based on the captured target dimensions
            if sourceSize.width > 0, sourceSize.height > 0 {
                streamConfiguration.width = max(1, Int(sourceSize.width * quality.scaleFactor))
                streamConfiguration.height = max(1, Int(sourceSize.height * quality.scaleFactor))
            }

            let cancelBox = LockedCaptureTasks()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let resumeGate = ResumeGate()
                    let resumeOnce: (Result<Value, Error>) async -> Void = { result in
                        guard await resumeGate.shouldResume() else { return }
                        continuation.resume(with: result)
                    }

                    let timeoutTask = Task {
                        try await Task.sleep(for: .seconds(10))
                        await resumeOnce(
                            .failure(
                                NSError(
                                    domain: "CaptureServiceError",
                                    code: 26,
                                    userInfo: [
                                        NSLocalizedDescriptionKey: "Screenshot capture timeout"
                                    ]
                                )
                            )
                        )
                    }

                    let captureTask = Task {
                        do {
                            // Use SCScreenshotManager for taking screenshots
                            let image = try await SCScreenshotManager.captureImage(
                                contentFilter: contentFilter,
                                configuration: streamConfiguration
                            )

                            // Convert CGImage to Data
                            let imageData: Data
                            switch format {
                            case .png:
                                guard let pngData = image.pngData() else {
                                    throw NSError(
                                        domain: "CaptureServiceError",
                                        code: 28,
                                        userInfo: [
                                            NSLocalizedDescriptionKey: "Failed to create PNG data"
                                        ]
                                    )
                                }
                                imageData = pngData
                            case .jpeg:
                                guard let jpegData = image.jpegData(compressionQuality: 0.8) else {
                                    throw NSError(
                                        domain: "CaptureServiceError",
                                        code: 29,
                                        userInfo: [
                                            NSLocalizedDescriptionKey: "Failed to create JPEG data"
                                        ]
                                    )
                                }
                                imageData = jpegData
                            }

                            timeoutTask.cancel()
                            let screenshotValue = Value.data(mimeType: format.mimeType, imageData)
                            await resumeOnce(.success(screenshotValue))
                        } catch {
                            timeoutTask.cancel()
                            await resumeOnce(.failure(error))
                        }
                    }

                    cancelBox.register(timeoutTask: timeoutTask, captureTask: captureTask) {
                        Task { await resumeOnce(.failure(CancellationError())) }
                    }
                }
            } onCancel: {
                cancelBox.cancel()
            }
        }

    }
}

// MARK: - Photo Capture Delegate

private class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let format: ImageFormat
    private let quality: Double
    private let completion: (Result<Value, Swift.Error>) -> Void
    private var hasCompleted = false

    init(
        format: ImageFormat,
        quality: Double,
        completion: @escaping (Result<Value, Swift.Error>) -> Void
    ) {
        self.format = format
        self.quality = quality
        self.completion = completion
        super.init()
    }

    private func complete(with result: Result<Value, Error>) {
        guard !hasCompleted else { return }
        hasCompleted = true
        completion(result)
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let error = error {
            complete(with: .failure(error))
            return
        }

        guard let imageData = photo.fileDataRepresentation() else {
            complete(
                with: .failure(
                    NSError(
                        domain: "CaptureServiceError",
                        code: 6,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to get image data"]
                    )
                )
            )
            return
        }

        do {
            let processedData: Data
            let mimeType: String

            if format == .png {
                guard let image = NSImage(data: imageData),
                    let pngData = image.pngData()
                else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 7,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to convert to PNG"]
                    )
                }
                processedData = pngData
                mimeType = format.mimeType
            } else {
                guard let image = NSImage(data: imageData),
                    let jpegData = image.jpegData(compressionQuality: quality)
                else {
                    throw NSError(
                        domain: "CaptureServiceError",
                        code: 8,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to convert to JPEG"]
                    )
                }
                processedData = jpegData
                mimeType = format.mimeType
            }

            let imageValue = Value.data(mimeType: mimeType, processedData)
            complete(with: .success(imageValue))
        } catch {
            complete(with: .failure(error))
        }
    }
}

/// Coordinates cancellation of screenshot capture and timeout tasks from `withTaskCancellationHandler`.
private final class LockedCaptureTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var timeoutTask: Task<Void, Error>?
    private var captureTask: Task<Void, Never>?
    private var onCancel: (() -> Void)?

    func register(
        timeoutTask: Task<Void, Error>,
        captureTask: Task<Void, Never>,
        onCancel: @escaping () -> Void
    ) {
        let shouldCancelImmediately: Bool = lock.withLock {
            if cancelled { return true }
            self.timeoutTask = timeoutTask
            self.captureTask = captureTask
            self.onCancel = onCancel
            return false
        }
        if shouldCancelImmediately {
            timeoutTask.cancel()
            captureTask.cancel()
            onCancel()
        }
    }

    func cancel() {
        let (timeout, capture, handler) = lock.withLock {
            () -> (Task<Void, Error>?, Task<Void, Never>?, (() -> Void)?) in
            cancelled = true
            let result = (timeoutTask, captureTask, onCancel)
            timeoutTask = nil
            captureTask = nil
            onCancel = nil
            return result
        }
        timeout?.cancel()
        capture?.cancel()
        handler?()
    }
}
