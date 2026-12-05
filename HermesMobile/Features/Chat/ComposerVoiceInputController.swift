import AVFoundation
import Foundation
import Observation
import os
import OSLog
import SoundAnalysis
import Speech
import UIKit

typealias ComposerTranscriber = @MainActor (Data, String) async throws -> TranscribeResponse

@MainActor
@Observable
final class ComposerVoiceInputController {
    enum State: Equatable {
        case idle
        case requestingPermission
        case listening
        case serverListening
        case transcribing
    }

    private(set) var state: State = .idle {
        didSet {
            if state == .listening || state == .serverListening {
                recordingLease.acquire()
                startMetering()
            } else {
                recordingLease.release()
                stopMetering()
            }
        }
    }
    private(set) var errorMessage: String?
    private(set) var liveTranscript = ""
    private(set) var captureStartedAt: Date?
    @ObservationIgnored let levelMeter = ComposerVoiceLevelMeter()

    private let speechRecognizerFactory: (Locale) -> (any ComposerSpeechRecognizing)?
    private let supportedLocales: () -> Set<Locale>
    private let audioEngineFactory: () -> AVAudioEngine
    private var speechRecognizer: (any ComposerSpeechRecognizing)?
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let serverRecorder: any ComposerServerRecording
    private var recordingURL: URL?
    private var draftUpdateSession = ComposerVoiceDraftUpdateSession()
    private var draftState: (() -> ComposerVoiceDraftState)?
    private var updateDraft: ((ComposerVoiceDraftUpdate) -> Void)?
    private var suppressNextRecognitionError = false
    private var activatedAudioSessionForRecording = false
    private var audioTapInstalled = false
    private var ownsAudioCapture = false
    @ObservationIgnored private var transcriptionTask: Task<Void, Never>?
    @ObservationIgnored private var toggleTask: Task<Void, Never>?
    @ObservationIgnored private var meteringTask: Task<Void, Never>?
    @ObservationIgnored private let onDeviceDecibels = OSAllocatedUnfairLock<Float?>(initialState: nil)
    private var activeTranscriptionID: UUID?
    @ObservationIgnored private let recordingLease = ComposerDictationLease.live()
    private static weak var captureOwner: ComposerVoiceInputController?
    private var startID: UUID?
    private var recognitionID: UUID?
    private var isSuspended = false
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    private var resumeWaiter: CheckedContinuation<Void, Never>?
    private let microphonePermission: () async -> Bool
    private let speechAuthorization: () async -> SFSpeechRecognizerAuthorizationStatus
    private let mayRecord: @MainActor () -> Bool
    private let logger = Logger.hermesVoiceInput

    @ObservationIgnored var transcribe: ComposerTranscriber?
    @ObservationIgnored var providerPreference = ComposerSTTProviderPreference.defaultValue

    init(
        speechRecognizerFactory: @escaping (Locale) -> (any ComposerSpeechRecognizing)? = { SFSpeechRecognizer(locale: $0) },
        supportedLocales: @escaping () -> Set<Locale> = { SFSpeechRecognizer.supportedLocales() },
        audioEngineFactory: @escaping () -> AVAudioEngine = { AVAudioEngine() },
        microphonePermission: @escaping () async -> Bool = { await ComposerVoiceMicrophonePermissionRequester.request() },
        speechAuthorization: @escaping () async -> SFSpeechRecognizerAuthorizationStatus = {
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        },
        serverRecorder: (any ComposerServerRecording)? = nil,
        mayRecord: @escaping @MainActor () -> Bool = {
            ComposerVoiceInputStartPolicy.canStart(
                appIsActive: UIApplication.shared.applicationState == .active,
                appIsLocked: AppLock.shared.isLocked)
        }
    ) {
        self.speechRecognizerFactory = speechRecognizerFactory
        self.supportedLocales = supportedLocales
        self.audioEngineFactory = audioEngineFactory
        self.microphonePermission = microphonePermission
        self.speechAuthorization = speechAuthorization
        self.mayRecord = mayRecord
        self.serverRecorder = serverRecorder ?? ComposerServerAudioRecorder()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            MainActor.assumeIsolated {
                guard let self else { return }
                if type == .began { self.suspend() }
                else if type == .ended { self.resume() }
            }
        }
    }

    deinit {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
    }

    var isListening: Bool {
        state == .listening || state == .serverListening || state == .transcribing
    }

    var isRequestingPermission: Bool {
        state == .requestingPermission
    }

    @discardableResult
    func scheduleToggle(
        draftState: @escaping () -> ComposerVoiceDraftState,
        updateDraft: @escaping (ComposerVoiceDraftUpdate) -> Void
    ) -> Task<Void, Never> {
        toggleTask?.cancel()
        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.toggle(draftState: draftState, updateDraft: updateDraft)
        }
        toggleTask = task
        return task
    }

    func toggle(
        draftState: @escaping () -> ComposerVoiceDraftState,
        updateDraft: @escaping (ComposerVoiceDraftUpdate) -> Void
    ) async {
        guard !Task.isCancelled else { return }
        if isListening {
            stopKeepingTranscript()
        } else {
            await start(draftState: draftState, updateDraft: updateDraft)
        }
    }

    func suspend() {
        toggleTask?.cancel()
        toggleTask = nil
        guard !isSuspended else { return }
        isSuspended = true
        startID = nil
        switch state {
        case .serverListening:
            stopAudio(cancelTask: true)
            state = .transcribing
        case .listening, .requestingPermission:
            stopKeepingTranscript()
        case .idle, .transcribing:
            break
        }
    }

    func resume() {
        guard mayRecord() else { return }
        isSuspended = false
        resumeWaiter?.resume()
        resumeWaiter = nil
        if state == .transcribing, transcriptionTask == nil, let recordingURL {
            beginTranscription(recordingURL: recordingURL)
        }
    }

    private func waitUntilResumed() async {
        if !mayRecord() { isSuspended = true }
        if isSuspended, !Task.isCancelled {
            await withCheckedContinuation { resumeWaiter = $0 }
        }
    }

    func stopKeepingTranscript() {
        startID = nil
        suppressNextRecognitionError = true
        switch state {
        case .serverListening:
            stopServerRecordingAndTranscribe()
        case .transcribing:
            cancelServerTranscription()
            stopAcceptingDraftUpdates()
            stopAudio(cancelTask: true)
            state = .idle
        case .idle, .requestingPermission, .listening:
            stopAcceptingDraftUpdates()
            stopAudio(cancelTask: false)
            state = .idle
        }
    }

    func cancel() {
        if let draftState, let updateDraft, let restored = draftUpdateSession.restoredDraft(current: draftState()) {
            updateDraft(restored)
        }
        stopBeforeSubmittingDraft()
    }

    func dismissError() {
        errorMessage = nil
    }

    func stopBeforeSubmittingDraft() {
        toggleTask?.cancel()
        toggleTask = nil
        startID = nil
        suppressNextRecognitionError = true
        cancelServerTranscription()
        stopAcceptingDraftUpdates()
        discardServerRecording()
        stopAudio(cancelTask: true)
        state = .idle
    }

    private func start(
        draftState: @escaping () -> ComposerVoiceDraftState,
        updateDraft: @escaping (ComposerVoiceDraftUpdate) -> Void
    ) async {
        guard state == .idle, mayRecord(), !Task.isCancelled else { return }
        if let owner = Self.captureOwner, owner !== self { owner.stopBeforeSubmittingDraft() }
        Self.captureOwner = self
        isSuspended = false
        let id = UUID()
        startID = id

        logger.info("Voice input start requested")
        errorMessage = nil
        liveTranscript = ""
        suppressNextRecognitionError = false
        cancelServerTranscription()
        discardServerRecording()
        draftUpdateSession.begin(draftState())
        self.draftState = draftState
        self.updateDraft = updateDraft
        state = .requestingPermission

        let canUseServer = transcribe != nil
        let canUseOnDevice = onDeviceSpeechRecognizerForRecording() != nil
        let providers = ComposerSTTProviderPolicy.orderedProviders(
            preference: providerPreference,
            serverConfigured: canUseServer,
            onDeviceSupported: canUseOnDevice
        )

        guard let provider = providers.first else {
            fail(
                unavailableMessage(
                    serverConfigured: canUseServer,
                    onDeviceSupported: canUseOnDevice
                ),
                logCategory: .speechUnavailable
            )
            return
        }

        await start(provider: provider, startID: id)
        if Task.isCancelled, startID == id { stopBeforeSubmittingDraft() }
    }

    private func start(provider: ComposerSTTProvider, startID: UUID) async {
        switch provider {
        case .server:
            await startServerProvider(startID: startID)
        case .onDevice:
            await startOnDeviceProvider(startID: startID)
        }
    }

    private func startServerProvider(startID: UUID) async {
        let isMicrophonePermissionGranted = await requestMicrophonePermission()
        logger.info("Server voice input microphone permission completed granted=\(isMicrophonePermissionGranted, privacy: .public)")
        guard self.startID == startID, state == .requestingPermission, !Task.isCancelled else { return }
        guard isMicrophonePermissionGranted else {
            fail(
                String(localized: "Microphone access is disabled. Enable it in Settings to use voice input."),
                logCategory: .microphonePermission
            )
            return
        }

        guard mayRecord() else {
            fail(
                ComposerVoiceInputError.appNotActive.localizedDescription,
                logCategory: .appNotActive
            )
            return
        }

        do {
            try startServerRecording()
            state = .serverListening
        } catch {
            await fallbackOrFail(
                from: .server,
                message: error.localizedDescription,
                logCategory: Self.logCategory(for: error)
            )
        }
    }

    private func startOnDeviceProvider(startID: UUID) async {
        guard let speechRecognizer = onDeviceSpeechRecognizerForRecording() else {
            await fallbackOrFail(
                from: .onDevice,
                message: String(localized: "On-device speech recognition is not available for the current locale."),
                logCategory: .speechUnavailable
            )
            return
        }

        let speechStatus = await requestSpeechAuthorization()
        logger.info("Voice input speech authorization completed status=\(Self.logDescription(for: speechStatus), privacy: .public)")
        guard self.startID == startID, state == .requestingPermission, !Task.isCancelled else { return }
        guard speechStatus == .authorized else {
            await fallbackOrFail(
                from: .onDevice,
                message: Self.speechAuthorizationMessage(for: speechStatus),
                logCategory: .speechAuthorization
            )
            return
        }

        let isMicrophonePermissionGranted = await requestMicrophonePermission()
        logger.info("Voice input microphone permission completed granted=\(isMicrophonePermissionGranted, privacy: .public)")
        guard self.startID == startID, state == .requestingPermission, !Task.isCancelled else { return }
        guard isMicrophonePermissionGranted else {
            fail(
                String(localized: "Microphone access is disabled. Enable it in Settings to use voice input."),
                logCategory: .microphonePermission
            )
            return
        }

        guard mayRecord() else {
            fail(
                ComposerVoiceInputError.appNotActive.localizedDescription,
                logCategory: .appNotActive
            )
            return
        }

        do {
            try startRecognition(speechRecognizer: speechRecognizer)
            state = .listening
        } catch {
            await fallbackOrFail(
                from: .onDevice,
                message: error.localizedDescription,
                logCategory: Self.logCategory(for: error)
            )
        }
    }

    private func fallbackOrFail(
        from failedProvider: ComposerSTTProvider,
        message: String,
        logCategory: VoiceInputFailureLogCategory
    ) async {
        guard let id = startID, !Task.isCancelled, !isSuspended else { return }
        let fallback = ComposerSTTProviderPolicy.fallbackProvider(
            after: failedProvider,
            preference: providerPreference,
            serverConfigured: transcribe != nil,
            onDeviceSupported: onDeviceSpeechRecognizerForRecording() != nil
        )

        guard let fallback else {
            fail(message, logCategory: logCategory)
            return
        }

        logger.info("Voice input falling back after \(String(describing: failedProvider), privacy: .public)")
        state = .requestingPermission
        await start(provider: fallback, startID: id)
    }

    private func unavailableMessage(serverConfigured: Bool, onDeviceSupported: Bool) -> String {
        if providerPreference == .onDeviceOnly {
            return String(localized: "On-device speech recognition is not available for the current locale.")
        }

        if !serverConfigured && !onDeviceSupported {
            return String(localized: "Speech-to-text is not available right now.")
        }

        if !serverConfigured {
            return String(localized: "Server speech-to-text is not configured.")
        }

        return String(localized: "On-device speech recognition is not available for the current locale.")
    }

    static let serverRecordingSettings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
        AVSampleRateKey: serverRecordingSampleRate,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: serverRecordingBitrate
    ]

    static let serverRecordingSampleRate = 24_000.0
    static let serverRecordingBitrate = 48_000
    static let serverRecordingFileExtension = "m4a"
    static let maximumServerRecordingUploadBytes = 19 * 1_024 * 1_024

    static func serverRecordingFileSize(at url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize else {
            throw CocoaError(.fileReadUnknown)
        }
        return size
    }

    static func loadServerRecordingForUpload(
        fileSize: Int,
        dataLoader: () throws -> Data
    ) rethrows -> Data? {
        guard fileSize <= maximumServerRecordingUploadBytes else {
            return nil
        }
        return try dataLoader()
    }

    private func startServerRecording() throws {
        stopAudio(cancelTask: true)
        let id = startID
        serverRecorder.onFinish = { [weak self] in
            guard let self, self.startID == id, self.state == .serverListening else { return }
            if self.mayRecord() { self.stopKeepingTranscript() }
            else { self.suspend() }
        }
        recordingURL = try serverRecorder.start()
        ownsAudioCapture = true
        ComposerAudioCaptureState.shared.setCapturing(true)
        logger.info("Server voice input recording started")
    }

    private func stopServerRecordingAndTranscribe() {
        guard state == .serverListening, let recordingURL else {
            discardServerRecording()
            stopAudio(cancelTask: true)
            state = .idle
            return
        }
        stopAudio(cancelTask: true)
        state = .transcribing
        liveTranscript = ""
        beginTranscription(recordingURL: recordingURL)
    }

    private func beginTranscription(recordingURL: URL) {
        let transcriptionID = UUID()
        activeTranscriptionID = transcriptionID
        transcriptionTask = Task { [weak self] in
            await self?.finishServerRecording(
                recordingURL: recordingURL,
                transcriptionID: transcriptionID
            )
        }
    }

    private func finishServerRecording(recordingURL: URL, transcriptionID: UUID) async {
        await waitUntilResumed()
        guard isActiveTranscription(transcriptionID), !Task.isCancelled else {
            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            return
        }

        guard let transcribe else {
            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            fail(
                String(localized: "Server speech-to-text is not configured."),
                logCategory: .speechUnavailable
            )
            return
        }

        let fileSize: Int
        do {
            fileSize = try Self.serverRecordingFileSize(at: recordingURL)
        } catch {
            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            fail(error.localizedDescription, logCategory: .speechUnavailable)
            return
        }

        let audioData: Data?
        do {
            audioData = try Self.loadServerRecordingForUpload(
                fileSize: fileSize,
                dataLoader: {
                    try Data(contentsOf: recordingURL)
                }
            )
        } catch {
            await fallbackFromServerFailure(
                recordingURL: recordingURL,
                transcriptionID: transcriptionID,
                message: error.localizedDescription
            )
            return
        }

        guard let audioData else {
            await fallbackFromServerFailure(
                recordingURL: recordingURL,
                transcriptionID: transcriptionID,
                message: CocoaError(.fileReadTooLarge).localizedDescription
            )
            return
        }

        do {
            let response = try await transcribe(audioData, recordingURL.lastPathComponent)

            await waitUntilResumed()
            guard isActiveTranscription(transcriptionID), !Task.isCancelled else {
                cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
                return
            }

            let transcript = response.transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !transcript.isEmpty || (response.ok == true && response.error == nil) else {
                await fallbackFromServerFailure(
                    recordingURL: recordingURL,
                    transcriptionID: transcriptionID,
                    message: response.error ?? String(localized: "Transcription returned no text.")
                )
                return
            }
            if !transcript.isEmpty {
                liveTranscript = transcript
                writeTranscript(transcript)
            }
            stopAcceptingDraftUpdates()
            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            state = .idle
            suppressNextRecognitionError = false
        } catch {
            await waitUntilResumed()
            guard isActiveTranscription(transcriptionID), !Task.isCancelled else {
                cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
                return
            }

            await fallbackFromServerFailure(
                recordingURL: recordingURL,
                transcriptionID: transcriptionID,
                message: error.localizedDescription
            )
        }
    }

    private func fallbackFromServerFailure(
        recordingURL: URL,
        transcriptionID: UUID,
        message: String
    ) async {
        guard ComposerSTTProviderPolicy.fallbackProvider(
            after: .server,
            preference: providerPreference,
            serverConfigured: transcribe != nil,
            onDeviceSupported: onDeviceSpeechRecognizerForRecording() != nil
        ) == .onDevice,
              let speechRecognizer = onDeviceSpeechRecognizerForRecording()
        else {
            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            fail(message, logCategory: .speechUnavailable)
            return
        }

        await waitUntilResumed()
        guard isActiveTranscription(transcriptionID), !Task.isCancelled else { return }
        let speechStatus = await requestSpeechAuthorization()
        guard isActiveTranscription(transcriptionID), !Task.isCancelled else {
            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            return
        }
        guard speechStatus == .authorized else {
            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            fail(Self.speechAuthorizationMessage(for: speechStatus), logCategory: .speechAuthorization)
            return
        }

        do {
            let transcript = try await recognizeRecordedFile(
                recordingURL,
                speechRecognizer: speechRecognizer
            )
            await waitUntilResumed()
            guard isActiveTranscription(transcriptionID), !Task.isCancelled else {
                cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
                return
            }

            liveTranscript = transcript
            guard !transcript.isEmpty else {
                cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
                fail(
                    String(localized: "Transcription returned no text."),
                    logCategory: .speechUnavailable
                )
                return
            }
            writeTranscript(transcript)
            stopAcceptingDraftUpdates()
            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            state = .idle
            suppressNextRecognitionError = false
        } catch {
            await waitUntilResumed()
            guard isActiveTranscription(transcriptionID), !Task.isCancelled else {
                cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
                return
            }

            cleanupRecordingFile(recordingURL, transcriptionID: transcriptionID)
            fail(error.localizedDescription, logCategory: .speechUnavailable)
        }
    }

    private func recognizeRecordedFile(
        _ recordingURL: URL,
        speechRecognizer: any ComposerSpeechRecognizing
    ) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let request = SFSpeechURLRecognitionRequest(url: recordingURL)
                request.requiresOnDeviceRecognition = true
                request.shouldReportPartialResults = false

                let resumeBox = SpeechRecognitionContinuationBox()
                recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
                    Task { @MainActor in
                        guard let self, !resumeBox.didResume else { return }

                        if let error {
                            resumeBox.didResume = true
                            self.recognitionTask = nil
                            continuation.resume(throwing: error)
                            return
                        }

                        guard let result, result.isFinal else { return }
                        let transcript = result.bestTranscription.formattedString
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        resumeBox.didResume = true
                        self.recognitionTask = nil
                        continuation.resume(returning: transcript)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.recognitionTask?.cancel()
                self.recognitionTask = nil
            }
        }
    }

    private func isActiveTranscription(_ transcriptionID: UUID) -> Bool {
        activeTranscriptionID == transcriptionID
    }

    private func cleanupRecordingFile(_ recordingURL: URL, transcriptionID: UUID) {
        try? FileManager.default.removeItem(at: recordingURL)
        if isActiveTranscription(transcriptionID) {
            self.recordingURL = nil
            activeTranscriptionID = nil
            transcriptionTask = nil
        }
    }

    private func startRecognition(speechRecognizer: any ComposerSpeechRecognizing) throws {
        stopAudio(cancelTask: true)
        logger.info("Voice input audio startup preparing")

        guard mayRecord() else {
            throw ComposerVoiceInputError.appNotActive
        }

        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(
            ComposerVoiceAudioSessionConfiguration.category,
            mode: ComposerVoiceAudioSessionConfiguration.mode,
            options: ComposerVoiceAudioSessionConfiguration.options
        )
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        activatedAudioSessionForRecording = true
        logger.info(
            "Voice input audio session active inputAvailable=\(audioSession.isInputAvailable, privacy: .public) sampleRate=\(audioSession.sampleRate, privacy: .public) inputChannels=\(audioSession.inputNumberOfChannels, privacy: .public)"
        )
        try ComposerVoiceInputStartPolicy.validateAudioSessionInput(
            isInputAvailable: audioSession.isInputAvailable,
            sampleRate: audioSession.sampleRate,
            inputNumberOfChannels: audioSession.inputNumberOfChannels
        )

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        recognitionRequest = request

        let audioEngine = audioEngineFactory()
        self.audioEngine = audioEngine
        try ComposerVoiceInputStartPolicy.validateAudioEngine(isRunning: audioEngine.isRunning)

        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        try ComposerVoiceInputPreflight.validate(recordingFormat: recordingFormat)
        logger.info(
            "Voice input installing audio tap sampleRate=\(recordingFormat.sampleRate, privacy: .public) channels=\(recordingFormat.channelCount, privacy: .public)"
        )
        let onDeviceDecibels = onDeviceDecibels
        inputNode.installTap(onBus: 0, bufferSize: 1_024, format: recordingFormat) { [weak request] buffer, _ in
            request?.append(buffer)
            let decibels = ComposerVoiceLevelMeter.decibels(of: buffer)
            onDeviceDecibels.withLock { $0 = decibels }
        }
        audioTapInstalled = true
        logger.info("Voice input audio tap installed")

        audioEngine.prepare()

        let id = UUID()
        recognitionID = id
        recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.recognitionID == id else { return }
                self.handleRecognition(result: result, error: error)
            }
        }

        try audioEngine.start()
        ownsAudioCapture = true
        ComposerAudioCaptureState.shared.setCapturing(true)
        logger.info("Voice input audio engine started")
    }

    private func handleRecognition(result: SFSpeechRecognitionResult?, error: Error?) {
        if let result {
            liveTranscript = result.bestTranscription.formattedString
            guard writeTranscript(liveTranscript) else {
                stopKeepingTranscript()
                return
            }
        }

        if let error {
            stopAcceptingDraftUpdates()
            stopAudio(cancelTask: false)
            state = .idle
            if suppressNextRecognitionError {
                suppressNextRecognitionError = false
                return
            }
            errorMessage = error.localizedDescription
        } else if result?.isFinal == true {
            stopAcceptingDraftUpdates()
            stopAudio(cancelTask: false)
            state = .idle
            suppressNextRecognitionError = false
        }
    }

    @discardableResult
    private func writeTranscript(_ transcript: String) -> Bool {
        guard let draftState, let updateDraft else { return true }
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        guard let update = draftUpdateSession.update(for: transcript, current: draftState()) else {
            stopAcceptingDraftUpdates()
            errorMessage = String(localized: "Dictation stopped because the draft changed.")
            return false
        }
        updateDraft(update)
        return true
    }

    private func stopAcceptingDraftUpdates() {
        draftUpdateSession.stopAcceptingUpdates()
        draftState = nil
        updateDraft = nil
    }

    private func startMetering() {
        meteringTask?.cancel()
        levelMeter.reset()
        captureStartedAt = Date()
        meteringTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: ComposerVoiceLevelMeter.sampleInterval)
                guard let self, !Task.isCancelled else { return }
                let decibels = self.state == .serverListening
                    ? self.serverRecorder.decibels
                    : self.onDeviceDecibels.withLock { $0 }
                self.levelMeter.push(decibels: decibels)
            }
        }
    }

    private func stopMetering() {
        meteringTask?.cancel()
        meteringTask = nil
        captureStartedAt = nil
        onDeviceDecibels.withLock { $0 = nil }
    }

    private func stopAudio(cancelTask: Bool) {
        recognitionID = nil
        recordingLease.release()
        if ownsAudioCapture {
            ownsAudioCapture = false
            ComposerAudioCaptureState.shared.setCapturing(false)
        }

        serverRecorder.onFinish = nil
        serverRecorder.stop()

        if let audioEngine {
            if audioEngine.isRunning {
                audioEngine.stop()
                logger.info("Voice input audio engine stopped")
            }

            if audioTapInstalled {
                audioEngine.inputNode.removeTap(onBus: 0)
                audioTapInstalled = false
                logger.info("Voice input audio tap removed")
            }

            audioEngine.reset()
        }
        audioEngine = nil

        recognitionRequest?.endAudio()

        if cancelTask {
            recognitionTask?.cancel()
        }

        recognitionTask = nil
        recognitionRequest = nil

        if activatedAudioSessionForRecording {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            activatedAudioSessionForRecording = false
            logger.info("Voice input audio session deactivated")
        }
    }

    private func discardServerRecording() {
        serverRecorder.onFinish = nil
        serverRecorder.stop()

        if let recordingURL {
            try? FileManager.default.removeItem(at: recordingURL)
            self.recordingURL = nil
        }
    }

    private func cancelServerTranscription() {
        transcriptionTask?.cancel()
        transcriptionTask = nil
        activeTranscriptionID = nil
        resumeWaiter?.resume()
        resumeWaiter = nil
        if let recordingURL {
            try? FileManager.default.removeItem(at: recordingURL)
            self.recordingURL = nil
        }
    }

    private func onDeviceSpeechRecognizerForRecording() -> (any ComposerSpeechRecognizing)? {
        if let speechRecognizer {
            return speechRecognizer.supportsOnDeviceRecognition ? speechRecognizer : nil
        }

        let speechRecognizer = ComposerSpeechLocalePolicy.firstAvailable(
            in: ComposerSpeechLocalePolicy.candidates(
                current: .current,
                preferredLanguages: Locale.preferredLanguages
            ),
            supportedLocales: supportedLocales()
        ) { locale -> (any ComposerSpeechRecognizing)? in
            guard let recognizer = self.speechRecognizerFactory(locale),
                  recognizer.supportsOnDeviceRecognition
            else { return nil }
            return recognizer
        }
        self.speechRecognizer = speechRecognizer
        return speechRecognizer
    }

    private func fail(_ message: String, logCategory: VoiceInputFailureLogCategory) {
        logger.error("Voice input failed category=\(logCategory.rawValue, privacy: .public)")
        suppressNextRecognitionError = false
        stopAcceptingDraftUpdates()
        cancelServerTranscription()
        discardServerRecording()
        stopAudio(cancelTask: true)
        state = .idle
        errorMessage = message
    }

    private func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await speechAuthorization()
    }

    private func requestMicrophonePermission() async -> Bool {
        await microphonePermission()
    }

    private static func speechAuthorizationMessage(for status: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch status {
        case .denied:
            return String(localized: "Speech recognition is disabled. Enable it in Settings to use voice input.")
        case .restricted:
            return String(localized: "Speech recognition is restricted on this device.")
        case .notDetermined:
            return String(localized: "Speech recognition permission was not granted.")
        case .authorized:
            return ""
        @unknown default:
            return String(localized: "Speech recognition is not available right now.")
        }
    }

    private static func logDescription(for status: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch status {
        case .denied:
            return "denied"
        case .restricted:
            return "restricted"
        case .notDetermined:
            return "notDetermined"
        case .authorized:
            return "authorized"
        @unknown default:
            return "unknown"
        }
    }

    private static func logCategory(for error: Error) -> VoiceInputFailureLogCategory {
        guard let voiceError = error as? ComposerVoiceInputError else {
            return .audioStartup
        }

        switch voiceError {
        case .noAudioInput:
            return .noAudioInput
        case .invalidInputFormat:
            return .invalidInputFormat
        case .appNotActive:
            return .appNotActive
        case .audioEngineAlreadyRunning, .audioRecorderStartFailed:
            return .audioEngineAlreadyRunning
        }
    }
}

private final class SpeechRecognitionContinuationBox {
    var didResume = false
}

enum ComposerVoiceMicrophonePermissionRequester {
    static func request() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { isGranted in
                continuation.resume(returning: isGranted)
            }
        }
    }
}

enum ComposerVoiceAudioSessionConfiguration {
    static let category = AVAudioSession.Category.playAndRecord
    static let mode = AVAudioSession.Mode.measurement
    static let options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetooth]
}

enum ComposerVoiceInputError: LocalizedError {
    case noAudioInput
    case invalidInputFormat
    case appNotActive
    case audioEngineAlreadyRunning
    case audioRecorderStartFailed

    var errorDescription: String? {
        switch self {
        case .noAudioInput:
            return String(localized: "No microphone input is available. Check the Simulator or device microphone settings.")
        case .invalidInputFormat:
            return String(localized: "Voice input is not available because the microphone input format is invalid.")
        case .appNotActive:
            return String(localized: "Voice input can start only while Hermex is active.")
        case .audioEngineAlreadyRunning:
            return String(localized: "Voice input is already preparing the microphone. Try again in a moment.")
        case .audioRecorderStartFailed:
            return String(localized: "Voice input could not start recording. Try again in a moment.")
        }
    }
}

enum VoiceInputFailureLogCategory: String {
    case speechUnavailable
    case speechAuthorization
    case microphonePermission
    case appNotActive
    case noAudioInput
    case invalidInputFormat
    case audioEngineAlreadyRunning
    case audioStartup
}

enum ComposerSpeechLocalePolicy {
    static let preferredLanguageLimit = 3
    static let lastResortIdentifier = "en-US"

    static func candidates(current: Locale, preferredLanguages: [String]) -> [Locale] {
        let leading = distinct([current.identifier] + preferredLanguages).prefix(1 + preferredLanguageLimit)
        return distinct(leading + [lastResortIdentifier]).map(Locale.init(identifier:))
    }

    static func firstAvailable<Recognizer>(
        in candidates: [Locale],
        supportedLocales: Set<Locale>,
        recognizer: (Locale) -> Recognizer?
    ) -> Recognizer? {
        let supported = supportedLocales.sorted { $0.identifier < $1.identifier }
        let byExactIdentifier = Dictionary(
            supported.map { (exactIdentifier($0.identifier), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let byLanguageAndRegion = Dictionary(
            supported.map { (normalizedIdentifier($0.identifier), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for candidate in candidates {
            let match = byExactIdentifier[exactIdentifier(candidate.identifier)]
                ?? byLanguageAndRegion[normalizedIdentifier(candidate.identifier)]
            if let match, let result = recognizer(match) {
                return result
            }
        }
        return nil
    }

    static func normalizedIdentifier(_ identifier: String) -> String {
        let language = Locale(identifier: identifier).language
        if let code = language.languageCode?.identifier, let region = language.region?.identifier {
            return "\(code)-\(region)".lowercased()
        }
        return exactIdentifier(identifier)
    }

    private static func exactIdentifier(_ identifier: String) -> String {
        let base = identifier.split(separator: "@", maxSplits: 1).first.map(String.init) ?? identifier
        return base.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    private static func distinct<Identifiers: Sequence<String>>(_ identifiers: Identifiers) -> [String] {
        var seen = Set<String>()
        return identifiers.filter { seen.insert(normalizedIdentifier($0)).inserted }
    }
}

enum ComposerVoiceInputStartPolicy {
    static func canStart(appIsActive: Bool, appIsLocked: Bool = false) -> Bool {
        appIsActive && !appIsLocked
    }

    static func validateAudioSessionInput(
        isInputAvailable: Bool,
        sampleRate: Double,
        inputNumberOfChannels: Int
    ) throws {
        guard isInputAvailable else {
            throw ComposerVoiceInputError.noAudioInput
        }

        try ComposerVoiceInputPreflight.validate(
            sampleRate: sampleRate,
            channelCount: UInt32(max(inputNumberOfChannels, 0))
        )
    }

    static func validateAudioEngine(isRunning: Bool) throws {
        guard !isRunning else {
            throw ComposerVoiceInputError.audioEngineAlreadyRunning
        }
    }
}

enum ComposerVoiceInputPreflight {
    static let validSampleRateRange: ClosedRange<Double> = 8_000...192_000
    static let validChannelCountRange: ClosedRange<UInt32> = 1...16

    static func validate(sampleRate: Double, channelCount: UInt32) throws {
        guard sampleRate.isFinite,
              validSampleRateRange.contains(sampleRate),
              validChannelCountRange.contains(channelCount)
        else {
            throw ComposerVoiceInputError.invalidInputFormat
        }
    }

    static func validate(recordingFormat: AVAudioFormat) throws {
        try validate(
            sampleRate: recordingFormat.sampleRate,
            channelCount: recordingFormat.channelCount
        )
    }
}

struct ComposerVoiceDraftState {
    let text: String
    let selection: ComposerSelection
}

struct ComposerVoiceDraftUpdate: Equatable {
    let text: String
    let caret: NSRange
}

enum ComposerVoiceDraftComposer {
    static func replacing(_ range: NSRange, in text: String, with transcript: String) -> ComposerVoiceDraftUpdate? {
        let draft = text as NSString
        guard range.location >= 0, range.length >= 0, range.upperBound <= draft.length,
              isCharacterBoundary(range.location, in: draft),
              isCharacterBoundary(range.upperBound, in: draft)
        else { return nil }

        let transcript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = transcript.first, let last = transcript.last else { return nil }

        let before = range.location > 0 ? character(at: range.location - 1, in: draft) : nil
        let after = range.upperBound < draft.length ? character(at: range.upperBound, in: draft) : nil
        let leading = before.map { needsSpace(between: $0, and: first) } == true ? " " : ""
        let trailing = after.map { needsSpace(between: last, and: $0) } == true ? " " : ""

        let insertion = leading + transcript + trailing
        return ComposerVoiceDraftUpdate(
            text: draft.replacingCharacters(in: range, with: insertion),
            caret: NSRange(location: range.location + (insertion as NSString).length, length: 0)
        )
    }

    private static func needsSpace(between left: Character, and right: Character) -> Bool {
        guard !isUnspacedScript(left), !isUnspacedScript(right) else { return false }
        let endsWord = left.isLetter || left.isNumber || left.isSymbol || ".,;:!?)]}\u{201D}\u{2019}\u{2026}".contains(left)
        let startsWord = right.isLetter || right.isNumber || right.isSymbol || "/@#([{\u{201C}\u{2018}".contains(right)
        return endsWord && startsWord
    }

    private static func isUnspacedScript(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x2E80...0x303F,
             0x3040...0x30FF,
             0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0xFF00...0xFFEF,
             0x20000...0x3FFFF:
            return true
        default:
            return false
        }
    }

    private static func isCharacterBoundary(_ index: Int, in text: NSString) -> Bool {
        index == text.length || text.rangeOfComposedCharacterSequence(at: index).location == index
    }

    private static func character(at index: Int, in text: NSString) -> Character? {
        text.substring(with: text.rangeOfComposedCharacterSequence(at: index)).first
    }
}

struct ComposerVoiceDraftUpdateSession {
    private struct Ownership {
        let original: ComposerVoiceDraftUpdate
        let generation: Int
        var expectedText: String
        var range: NSRange
        var hasWritten = false

        init(_ draft: ComposerVoiceDraftState, range: NSRange) {
            original = ComposerVoiceDraftUpdate(text: draft.text, caret: draft.selection.range)
            generation = draft.selection.publishGeneration
            expectedText = draft.text
            self.range = range
        }

        init(insertingAtCaretOf draft: ComposerVoiceDraftState) {
            let caret = min(max(0, draft.selection.range.location), (draft.text as NSString).length)
            self.init(draft, range: NSRange(location: caret, length: 0))
        }
    }

    private var ownership: Ownership?

    mutating func begin(_ draft: ComposerVoiceDraftState) {
        ownership = Ownership(draft, range: draft.selection.range)
    }

    mutating func stopAcceptingUpdates() {
        ownership = nil
    }

    mutating func update(for transcript: String, current: ComposerVoiceDraftState) -> ComposerVoiceDraftUpdate? {
        guard var ownership else { return nil }
        var update = Self.isUnchanged(current, since: ownership)
            ? ComposerVoiceDraftComposer.replacing(ownership.range, in: current.text, with: transcript)
            : nil
        if update == nil, !ownership.hasWritten {
            ownership = Ownership(insertingAtCaretOf: current)
            update = ComposerVoiceDraftComposer.replacing(ownership.range, in: current.text, with: transcript)
        }
        guard let update else { return nil }

        ownership.expectedText = update.text
        ownership.range.length = update.caret.location - ownership.range.location
        ownership.hasWritten = true
        self.ownership = ownership
        return update
    }

    func restoredDraft(current: ComposerVoiceDraftState) -> ComposerVoiceDraftUpdate? {
        guard let ownership, Self.isUnchanged(current, since: ownership),
              current.text != ownership.original.text
        else { return nil }
        return ownership.original
    }

    private static func isUnchanged(_ current: ComposerVoiceDraftState, since ownership: Ownership) -> Bool {
        current.text == ownership.expectedText
            && current.selection.publishGeneration == ownership.generation
    }
}

@MainActor
@Observable
final class ComposerVoiceLevelMeter {
    static let sampleInterval = Duration.milliseconds(80)
    private static let sampleCount = 64
    private static let noiseFloorDecibels: Float = -60

    private(set) var levels = [Float](repeating: 0, count: sampleCount)

    func reset() {
        levels = [Float](repeating: 0, count: Self.sampleCount)
    }

    func push(decibels: Float?) {
        levels.removeFirst()
        levels.append(Self.level(decibels: decibels))
    }

    private static func level(decibels: Float?) -> Float {
        guard let decibels, decibels.isFinite, decibels > noiseFloorDecibels else { return 0 }
        guard decibels < 0 else { return 1 }
        let floor = pow(10, noiseFloorDecibels / 20)
        return ((pow(10, decibels / 20) - floor) / (1 - floor)).squareRoot()
    }

    nonisolated static func decibels(of buffer: AVAudioPCMBuffer) -> Float? {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return nil }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<count { sum += samples[index] * samples[index] }
        let rms = (sum / Float(count)).squareRoot()
        return rms > 0 ? 20 * log10(rms) : nil
    }
}

private extension Logger {
    static let hermesVoiceInput = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "HermesMobile",
        category: "VoiceInput"
    )
}

@MainActor
final class ComposerDictationLease {
    private let readIdle: () -> Bool
    private let writeIdle: (Bool) -> Void
    private let writeOrientation: (UIInterfaceOrientationMask?) -> Void
    private var previousIdle: Bool?
    private weak var scene: UIWindowScene?
    private static var lockedSceneID: String?
    private static var lockedOrientation: UIInterfaceOrientationMask?

    init(readIdle: @escaping () -> Bool, writeIdle: @escaping (Bool) -> Void,
         writeOrientation: @escaping (UIInterfaceOrientationMask?) -> Void) {
        self.readIdle = readIdle
        self.writeIdle = writeIdle
        self.writeOrientation = writeOrientation
    }

    static func live() -> ComposerDictationLease {
        ComposerDictationLease(
            readIdle: { UIApplication.shared.isIdleTimerDisabled },
            writeIdle: { UIApplication.shared.isIdleTimerDisabled = $0 },
            writeOrientation: { mask in lockedOrientation = mask }
        )
    }

    func acquire() {
        guard previousIdle == nil else { return }
        scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard let scene else { return }
        Self.lockedSceneID = scene.session.persistentIdentifier
        acquire(isPhone: scene.traitCollection.userInterfaceIdiom == .phone,
                orientation: scene.interfaceOrientation)
        invalidateOrientation()
    }

    func acquire(isPhone: Bool, orientation: UIInterfaceOrientation) {
        guard isPhone, previousIdle == nil else { return }
        previousIdle = readIdle()
        writeIdle(true)
        let mask: UIInterfaceOrientationMask
        switch orientation {
        case .landscapeLeft: mask = .landscapeLeft
        case .landscapeRight: mask = .landscapeRight
        case .portraitUpsideDown: mask = .portraitUpsideDown
        default: mask = .portrait
        }
        writeOrientation(mask)
    }

    func release() {
        guard let previousIdle else { return }
        self.previousIdle = nil
        writeIdle(previousIdle)
        writeOrientation(nil)
        invalidateOrientation()
        scene = nil
    }

    static func supportedOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        if let scene = window?.windowScene,
           scene.session.persistentIdentifier == lockedSceneID, let lockedOrientation {
            return lockedOrientation
        }
        return window?.traitCollection.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    private func invalidateOrientation() {
        for window in scene?.windows ?? [] {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }
}

protocol ComposerSpeechRecognizing: AnyObject {
    var supportsOnDeviceRecognition: Bool { get }
    func recognitionTask(
        with request: SFSpeechRecognitionRequest,
        resultHandler: @escaping (SFSpeechRecognitionResult?, (any Error)?) -> Void
    ) -> SFSpeechRecognitionTask
}

extension SFSpeechRecognizer: ComposerSpeechRecognizing {}

@MainActor
protocol ComposerServerRecording: AnyObject {
    var onFinish: (() -> Void)? { get set }
    var decibels: Float? { get }
    func start() throws -> URL
    func stop()
}

@MainActor
private final class ComposerServerAudioRecorder: NSObject, ComposerServerRecording, AVAudioRecorderDelegate {
    var onFinish: (() -> Void)?
    private var recorder: AVAudioRecorder?
    private var ownsAudioSession = false

    func start() throws -> URL {
        let session = AVAudioSession.sharedInstance()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermex-composer-stt-\(UUID().uuidString)")
            .appendingPathExtension(ComposerVoiceInputController.serverRecordingFileExtension)
        do {
            try session.setCategory(ComposerVoiceAudioSessionConfiguration.category,
                                    mode: ComposerVoiceAudioSessionConfiguration.mode,
                                    options: ComposerVoiceAudioSessionConfiguration.options)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            ownsAudioSession = true
            try ComposerVoiceInputStartPolicy.validateAudioSessionInput(
                isInputAvailable: session.isInputAvailable, sampleRate: session.sampleRate,
                inputNumberOfChannels: session.inputNumberOfChannels)
            let recorder = try AVAudioRecorder(url: url, settings: ComposerVoiceInputController.serverRecordingSettings)
            self.recorder = recorder
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            recorder.prepareToRecord()
            guard recorder.record() else { throw ComposerVoiceInputError.audioRecorderStartFailed }
            return url
        } catch {
            stop()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    var decibels: Float? {
        guard let recorder else { return nil }
        recorder.updateMeters()
        return recorder.averagePower(forChannel: 0)
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === recorder else { return }
            self.onFinish?()
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === recorder else { return }
            self.onFinish?()
        }
    }

    func stop() {
        recorder?.delegate = nil
        recorder?.stop()
        recorder = nil
        if ownsAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsAudioSession = false
        }
    }
}

@MainActor
@Observable
final class HandsFreeVoice {
    enum Phase: Equatable { case off, listening, transcribing, thinking, speaking }

    struct Hooks {
        let chatID: String
        let transcribe: ComposerTranscriber
        let send: @MainActor (String, Bool) async -> Bool
        let stopReply: @MainActor () async -> Void
        let isReplying: @MainActor () -> Bool
        let latestReply: @MainActor () -> Reply?
        let speech: @MainActor (String) async throws -> Data?
        let openSpeechStream: @MainActor () async throws -> HermesSpeakStream?
        let forwardReplyText: @MainActor (((String) -> Void)?) -> Void
        let presence: @MainActor () -> PushPresence.Viewer?
        let toolStarts: @MainActor () -> Int
        let isCompacting: @MainActor () -> Bool
        let compactionsSettled: @MainActor () -> Int
        let isConnected: @MainActor () -> Bool
    }

    struct Reply: Equatable {
        let id: String
        let text: String
    }

    private enum StreamOutcome {
        case played(armed: Bool)
        case cutShort(remainder: String)
        case silent
        case aborted
    }

    static let shared = HandsFreeVoice()

    private(set) var phase: Phase = .off
    private(set) var lastError: String?
    private(set) var pendingPermissionChatID: String?
    private(set) var isMuted = false
    private(set) var isEnding = false
    var isOn: Bool { phase != .off }
    var holdsMicrophone: Bool { isOn || isEnding || pendingPermissionChatID != nil }

    func isInCall(_ chatID: String) -> Bool { isOn && hooks?.chatID == chatID }

    @ObservationIgnored private var hooks: Hooks?
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private let capture = HandsFreeCapture()
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let player = AVAudioPlayerNode()
    @ObservationIgnored private var cueOnPlayer = false
    @ObservationIgnored private var workingCue: Task<Void, Never>?
    @ObservationIgnored private var compactionNotice: AVAudioPCMBuffer?
    @ObservationIgnored private var compactionAnnounced = false
    @ObservationIgnored private var announcing: Task<Void, Never>?
    @ObservationIgnored private var held: [String] = []
    @ObservationIgnored private var noticePlaying = false
    @ObservationIgnored private var holding: Task<Void, Never>?
    @ObservationIgnored private var settledBeforeHold = 0
    @ObservationIgnored private var playerDone: HandsFreePlaybackDone?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastSpokenReplyID: String?
    @ObservationIgnored private var activeStream: HermesSpeakStream?
    @ObservationIgnored private var openingStream: Task<HermesSpeakStream?, Never>?
    @ObservationIgnored private var queuedBuffers = 0
    @ObservationIgnored private var interruptedReply = false
    @ObservationIgnored private var pendingEcho: HandsFreeEcho?
    @ObservationIgnored private var framesPlayed = 0
    @ObservationIgnored private var playbackGeneration = 0
    @ObservationIgnored private var aborting: Task<Void, Never>?

    func register(_ hooks: Hooks) {
        guard !isOn || self.hooks?.chatID == hooks.chatID else { return }
        self.hooks = hooks
    }

    func chatClosed(_ chatID: String) {
        guard hooks?.chatID == chatID else { return }
        pendingPermissionChatID = nil
        stop()
        hooks = nil
    }

    func toggleMute() {
        guard isOn else { return }
        isMuted.toggle()
        capture.setMuted(isMuted)
        print("[handsfree] microphone \(isMuted ? "muted" : "unmuted")")
    }

    func toggle() {
        if isOn { return stop() }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            start()
        case .undetermined:
            guard pendingPermissionChatID == nil, let chatID = hooks?.chatID else { return }
            pendingPermissionChatID = chatID
            Task { [weak self] in
                let granted = await ComposerVoiceMicrophonePermissionRequester.request()
                guard let self, self.pendingPermissionChatID == chatID else { return }
                self.pendingPermissionChatID = nil
                guard granted else { return self.microphoneDenied() }
                guard self.hooks?.chatID == chatID, !AppLock.shared.isLocked,
                      UIApplication.shared.applicationState == .active else { return }
                self.start()
            }
        default:
            microphoneDenied()
        }
    }

    func clearError() { lastError = nil }

    private func microphoneDenied() {
        lastError = String(localized: "Hermex needs microphone access for calls. Turn it on in Settings.")
    }

    private func start() {
        guard !isOn, !isEnding, hooks != nil else { return }
        lastError = nil
        do {
            try startAudio()
        } catch {
            lastError = error.localizedDescription
            print("[handsfree] audio start failed: \(error)")
            stopAudio()
            return
        }
        observeAudioSession()
        capture.onVoiceStart { [weak self] in
            DispatchQueue.main.async { self?.playVoiceStartCue() }
        }
        lastSpokenReplyID = hooks?.latestReply()?.id
        PushPresence.shared.updateCall(hooks?.presence())
        isMuted = false
        capture.setMuted(false)
        phase = .listening
        playCue(HandsFreeCue.callStartBuffer)
        loop = Task { [weak self] in await self?.run() }
    }

    func stop() {
        pendingPermissionChatID = nil
        guard isOn else { return }
        loop?.cancel()
        loop = nil
        capture.cancel()
        hooks?.forwardReplyText(nil)
        activeStream?.stop()
        activeStream = nil
        if let opening = openingStream { Task { await opening.value?.stop() } }
        openingStream = nil
        playbackGeneration += 1
        queuedBuffers = 0
        interruptedReply = false
        pendingEcho = nil
        aborting = nil
        announcing?.cancel()
        announcing = nil
        compactionAnnounced = false
        holding?.cancel()
        holding = nil
        held = []
        noticePlaying = false
        isMuted = false
        capture.setMuted(false)
        stopWorkingCue()
        player.stop()
        playerDone?.finish()
        playerDone = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        PushPresence.shared.updateCall(nil)
        phase = .off
        playEndCueThenStopAudio()
    }

    private func playEndCueThenStopAudio() {
        guard engineRunning() else { return stopAudio() }
        isEnding = true
        playCue(HandsFreeCue.callEndBuffer)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(HandsFreeCue.callEnd.seconds + 0.1))
            guard let self else { return }
            self.cueOnPlayer = false
            self.player.stop()
            self.stopAudio()
            self.isEnding = false
        }
    }

    private func run() async {
        var bargedIn = false
        while !Task.isCancelled, let hooks {
            phase = .listening
            let text: String
            if let saved = await takeHeld() {
                phase = .thinking
                while !Task.isCancelled, hooks.isCompacting() || !hooks.isConnected() {
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard !Task.isCancelled else { return }
                print("[handsfree] sending what was said during compaction")
                pendingEcho = nil
                text = saved
                bargedIn = false
            } else {
                if !bargedIn { capture.arm(.forRequest, onSpeechStart: nil) }
                bargedIn = false
                switch await capture.outcome() {
                case .cancelled:
                    return
                case .speech(let buffers):
                    guard !Task.isCancelled else { return }
                    let seconds = buffers.reduce(0) { $0 + Double($1.frameLength) / $1.format.sampleRate }
                    print("[handsfree] speech done, sending \(String(format: "%.1f", seconds)) s to transcription")
                    playCue(HandsFreeCue.voiceEndBuffer)
                    phase = .transcribing
                    let transcript = await transcribe(buffers, with: hooks)
                    let echo = pendingEcho
                    pendingEcho = nil
                    guard !Task.isCancelled else { return }
                    guard let transcript else { continue }
                    if let echo, echo.isEcho(of: transcript) {
                        bargedIn = await resumeAfterEcho(echo, hooks)
                        continue
                    }
                    text = transcript
                }
            }
            phase = .thinking
            await aborting?.value
            aborting = nil
            await hooks.stopReply()
            guard !Task.isCancelled else { return }
            let feed = HandsFreeReplyFeed()
            hooks.forwardReplyText { feed.add($0) }
            let opening = Task { @MainActor () -> HermesSpeakStream? in
                do { return try await hooks.openSpeechStream() } catch {
                    print("[handsfree] no speech stream: \(HermesConnectionLog.reason(error))")
                    return nil
                }
            }
            openingStream = opening
            let interrupted = interruptedReply
            interruptedReply = false
            let sent = await hooks.send(text, interrupted)
            if sent, !Task.isCancelled { PushPresence.shared.updateCall(hooks.presence()) }
            let opened = await opening.value
            guard !Task.isCancelled else {
                opened?.stop()
                return
            }
            openingStream = nil
            guard sent else {
                print("[handsfree] the spoken message was not sent")
                opened?.stop()
                hooks.forwardReplyText(nil)
                await playFailureCue()
                continue
            }
            listenWhileWorking()
            var remainder: String?
            if let stream = opened {
                feed.attach(stream)
                let outcome = await speakStreaming(stream, feed: feed, hooks)
                guard !Task.isCancelled else { return }
                hooks.forwardReplyText(nil)
                switch outcome {
                case .played(let armed):
                    lastSpokenReplyID = hooks.latestReply()?.id
                    bargedIn = armed
                    continue
                case .cutShort(let rest):
                    print("[handsfree] speech stream ended early; reading the rest")
                    lastSpokenReplyID = hooks.latestReply()?.id
                    remainder = rest
                case .silent:
                    print("[handsfree] speech stream was silent; reading the whole reply")
                case .aborted:
                    bargedIn = true
                    continue
                }
            } else {
                hooks.forwardReplyText(nil)
                await waitForReply(hooks)
            }
            guard !Task.isCancelled else { return }
            if phase == .listening {
                bargedIn = true
                continue
            }
            capture.endBargeIn()
            stopWorkingCue()
            let words: String
            if let remainder {
                words = remainder
            } else {
                guard let reply = hooks.latestReply(), reply.id != lastSpokenReplyID else {
                    print("[handsfree] no new reply to read")
                    await playFailureCue()
                    continue
                }
                lastSpokenReplyID = reply.id
                words = reply.text
            }
            phase = .speaking
            do {
                if let audio = try await hooks.speech(words), !Task.isCancelled {
                    bargedIn = await speakListeningForInterruption(audio, words: words)
                }
            } catch {
                print("[handsfree] speech failed: \(HermesConnectionLog.reason(error))")
                if !Task.isCancelled { await playFailureCue() }
            }
        }
    }

    private func speakListeningForInterruption(_ audio: Data, words: String) async -> Bool {
        armOverReply()
        let started = Date()
        await play(audio)
        if phase == .listening, interruptedReply {
            let heard = HandsFreeReplyFeed.heardEstimate(sent: words.count, seconds: Date().timeIntervalSince(started))
            pendingEcho = HandsFreeEcho(text: words, complete: true, heard: heard)
        }
        guard !Task.isCancelled else { return false }
        capture.endBargeIn()
        return true
    }

    private func speakStreaming(_ stream: HermesSpeakStream, feed: HandsFreeReplyFeed, _ hooks: Hooks) async -> StreamOutcome {
        guard phase != .listening else {
            stream.stop()
            return .aborted
        }
        activeStream = stream
        let generation = playbackGeneration
        let replyDone = HandsFreeFlag()
        let finisher = Task { @MainActor [weak self] in
            await self?.waitForReply(hooks)
            replyDone.isSet = true
            stream.finish()
        }
        let waitingForAudio = HandsFreeFlag()
        let gapCues = Task { @MainActor [weak self] in
            var tools = hooks.toolStarts()
            var silentSince: Date?
            var lastCue: Date?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let voice = self, !Task.isCancelled, generation == voice.playbackGeneration else { return }
                let count = hooks.toolStarts()
                let now = Date()
                guard voice.phase == .speaking, voice.queuedBuffers == 0, !replyDone.isSet else {
                    if voice.phase != .speaking || replyDone.isSet { tools = count }
                    silentSince = nil
                    lastCue = nil
                    continue
                }
                defer { tools = count }
                if voice.noteCompaction(hooks) { lastCue = now }
                if silentSince == nil {
                    print("[handsfree] reply audio ran out; waiting for more")
                    waitingForAudio.isSet = true
                }
                let since = silentSince ?? now
                silentSince = since
                guard HandsFreeCue.workingCueIsDue(toolStarted: count > tools, sinceCue: lastCue.map { now.timeIntervalSince($0) },
                                                   sinceSent: now.timeIntervalSince(since)) else { continue }
                lastCue = now
                voice.playWorkingCue()
            }
        }
        defer {
            finisher.cancel()
            gapCues.cancel()
            if activeStream === stream { activeStream = nil }
        }
        var sampleRate = 24_000.0
        var pcm: HandsFreePCM?
        var endedEarly = false
        var sentAtLastAudio = 0
        var framesReceived = 0
        var wav = HandsFreeWAVReader()
        receiving: while !Task.isCancelled, generation == playbackGeneration {
            let event: HermesSpeakStream.Event
            do { event = try await stream.next() } catch {
                if generation == playbackGeneration, phase != .listening {
                    print("[handsfree] speech stream failed: \(HermesConnectionLog.reason(error))")
                    endedEarly = true
                }
                break receiving
            }
            switch event {
            case .start(let rate):
                sampleRate = rate
            case .audio(let frame):
                guard generation == playbackGeneration, phase != .listening else { break receiving }
                let read = wav.read(frame)
                if let rate = read.sampleRate {
                    if pcm == nil { sampleRate = rate } else if rate != sampleRate { wav.fail() }
                }
                guard !wav.failed else {
                    print("[handsfree] speech stream sent unusable audio")
                    stream.stop()
                    endedEarly = true
                    break receiving
                }
                guard !read.pcm.isEmpty else { continue receiving }
                if pcm == nil {
                    guard let started = startStreamPlayback(sampleRate: sampleRate) else { break receiving }
                    pcm = started
                }
                if waitingForAudio.isSet {
                    print("[handsfree] reply audio resumed")
                    waitingForAudio.isSet = false
                }
                if cueOnPlayer, let format = pcm?.format {
                    cueOnPlayer = false
                    player.stop()
                    engine.disconnectNodeOutput(player)
                    engine.connect(player, to: engine.mainMixerNode, format: format)
                }
                if let buffer = pcm?.buffer(appending: read.pcm) {
                    framesReceived += Int(buffer.frameLength)
                    schedule(buffer, generation: generation)
                }
                sentAtLastAudio = feed.sentCount
            case .end(let failed):
                endedEarly = failed || !replyDone.isSet || wav.isMidPiece
                    || HandsFreeReplyFeed.audioFallsShort(sent: feed.sentCount, seconds: Double(framesReceived) / sampleRate)
                break receiving
            case .fallback:
                break receiving
            }
        }
        if phase == .listening, interruptedReply, framesPlayed > 0 {
            let heard = HandsFreeReplyFeed.heardEstimate(sent: feed.sentCount, seconds: Double(framesPlayed) / sampleRate)
            pendingEcho = HandsFreeEcho(text: feed.text, complete: false, heard: heard)
        }
        guard pcm != nil else {
            stream.stop()
            if phase == .listening { return .aborted }
            if generation == playbackGeneration { await finisher.value }
            return Task.isCancelled ? .played(armed: false) : .silent
        }
        await drainPlayback(generation: generation)
        print("[handsfree] reply audio ended")
        guard !Task.isCancelled else { return .played(armed: false) }
        if endedEarly, phase == .speaking {
            while !replyDone.isSet, phase == .speaking, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled else { return .played(armed: false) }
            let heard = HandsFreeReplyFeed.heardEstimate(sent: sentAtLastAudio, seconds: Double(framesReceived) / sampleRate)
            if phase == .speaking, let rest = feed.unheard(after: heard) { return .cutShort(remainder: rest) }
        }
        if phase == .speaking { try? await Task.sleep(for: .milliseconds(300)) }
        guard !Task.isCancelled else { return .played(armed: false) }
        capture.endBargeIn()
        return .played(armed: true)
    }

    private func startStreamPlayback(sampleRate: Double) -> HandsFreePCM? {
        guard let pcm = HandsFreePCM(sampleRate: sampleRate), engineRunning() else { return nil }
        print("[handsfree] reply audio started")
        stopWorkingCue()
        phase = .speaking
        queuedBuffers = 0
        framesPlayed = 0
        player.stop()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: pcm.format)
        armOverReply()
        return pcm
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, generation: Int) {
        queuedBuffers += 1
        let frames = Int(buffer.frameLength)
        player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, generation == self.playbackGeneration, self.queuedBuffers > 0 else { return }
                self.framesPlayed += frames
                self.queuedBuffers -= 1
                if self.queuedBuffers == 0 { self.playerDone?.finish() }
            }
        }
        if !player.isPlaying, engine.isRunning { player.play() }
    }

    private func engineRunning() -> Bool {
        if !engine.isRunning { try? engine.start() }
        guard engine.isRunning else {
            print("[handsfree] audio engine is not running; skipping playback")
            return false
        }
        return true
    }

    private func abandonPlayback() {
        guard phase == .speaking else { return }
        activeStream?.stop()
        activeStream = nil
        playbackGeneration += 1
        queuedBuffers = 0
        player.stop()
        playerDone?.finish()
    }

    private func drainPlayback(generation: Int) async {
        guard generation == playbackGeneration, phase == .speaking, queuedBuffers > 0 else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            playerDone = HandsFreePlaybackDone(continuation)
        }
        playerDone = nil
    }

    private func listenWhileWorking() {
        armWhileWorking()
        startWorkingCue()
    }

    private func armOverReply() {
        guard holding == nil else { return }
        capture.arm(.overReply) { [weak self] in
            DispatchQueue.main.async { self?.interruptPlayback() }
        }
    }

    private func armWhileWorking() {
        guard holding == nil else { return }
        capture.arm(.whileWorking) { [weak self] in
            DispatchQueue.main.async { self?.abortTurn() }
        }
    }

    private func holdUntilDone(_ hooks: Hooks) {
        guard holding == nil else { return }
        if held.isEmpty { settledBeforeHold = hooks.compactionsSettled() }
        print("[handsfree] spoke while compacting; holding it until compaction ends")
        holding = Task { [weak self] in
            guard let self else { return }
            defer { self.holding = nil }
            guard case .speech(let buffers) = await self.capture.outcome(), !Task.isCancelled else { return }
            if self.phase != .speaking { self.playCue(HandsFreeCue.voiceEndBuffer) }
            let text = await self.transcribe(buffers, with: hooks)
            guard !Task.isCancelled else { return }
            if let text, HandsFreeEcho(text: Self.compactingWords, complete: true, heard: 0).isEcho(of: text) {
                print("[handsfree] dropped held speech as the notice's echo")
            } else if let text {
                print("[handsfree] holding what was said")
                self.held.append(text)
            } else {
                print("[handsfree] held speech had no words")
            }
            self.holding = nil
            if self.sendHeldNow() { return }
            switch self.phase {
            case .thinking: self.armWhileWorking()
            case .speaking: self.armOverReply()
            default: break
            }
        }
    }

    @discardableResult
    private func sendHeldNow() -> Bool {
        guard holding == nil, !held.isEmpty, let hooks, !hooks.isCompacting(), hooks.isConnected(),
              hooks.compactionsSettled() > settledBeforeHold else { return false }
        switch phase {
        case .thinking:
            print("[handsfree] compaction over; stopping the turn to send what was said")
            abortTurn()
        case .speaking:
            print("[handsfree] compaction over; stopping the reply to send what was said")
            interruptPlayback()
        default:
            return false
        }
        return true
    }

    private func takeHeld() async -> String? {
        if holding != nil { print("[handsfree] turn over; collecting held speech (\(held.count) so far)") }
        await holding?.value
        holding = nil
        defer { held = [] }
        return held.isEmpty ? nil : held.joined(separator: " ")
    }

    private func noteCompaction(_ hooks: Hooks) -> Bool {
        guard hooks.isCompacting() else {
            compactionAnnounced = false
            sendHeldNow()
            return false
        }
        guard !compactionAnnounced else { return false }
        compactionAnnounced = true
        announcing?.cancel()
        announcing = Task { [weak self] in await self?.announceCompaction(hooks) }
        return true
    }

    private func announceCompaction(_ hooks: Hooks) async {
        print("[handsfree] compacting; saying so")
        if compactionNotice == nil {
            do {
                compactionNotice = try await hooks.speech(Self.compactingWords).flatMap(Self.pcmBuffer)
            } catch {
                print("[handsfree] compaction notice failed: \(HermesConnectionLog.reason(error))")
            }
        }
        let quiet = phase == .thinking
        guard !Task.isCancelled, let notice = compactionNotice, quiet || (phase == .speaking && queuedBuffers == 0) else { return }
        if quiet, holding == nil {
            capture.arm(.overReply) { [weak self] in
                DispatchQueue.main.async { self?.abortTurn() }
            }
        }
        guard engineRunning() else { return }
        print("[handsfree] compaction notice playing")
        noticePlaying = true
        playCue(notice) { [weak self] in
            guard let self, self.noticePlaying else { return }
            print("[handsfree] compaction notice ended")
            self.noticePlaying = false
            guard quiet, self.phase == .thinking else { return }
            self.armWhileWorking()
        }
    }

    private static let compactingWords = String(localized: "Please wait, I'm compacting the conversation.")

    private static func pcmBuffer(_ audio: Data) -> AVAudioPCMBuffer? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("handsfree-notice-\(UUID().uuidString).\(fileExtension(for: audio))")
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? audio.write(to: url)) != nil, let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil else { return nil }
        return buffer
    }

    private func startWorkingCue() {
        guard let hooks else { return }
        workingCue?.cancel()
        workingCue = Task { [weak self] in
            let sent = Date()
            var tools = hooks.toolStarts()
            var lastCue: Date?
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let voice = self, voice.phase == .thinking, !Task.isCancelled else { return }
                let count = hooks.toolStarts()
                defer { tools = count }
                let now = Date()
                if voice.noteCompaction(hooks) {
                    lastCue = now
                    continue
                }
                guard HandsFreeCue.workingCueIsDue(toolStarted: count > tools, sinceCue: lastCue.map { now.timeIntervalSince($0) },
                                                   sinceSent: now.timeIntervalSince(sent)) else { continue }
                lastCue = now
                voice.playWorkingCue()
            }
        }
    }

    private func playWorkingCue() {
        guard !noticePlaying else { return }
        print("[handsfree] working cue")
        playCue(HandsFreeCue.workingBuffer)
    }

    private func playVoiceStartCue() {
        guard phase == .listening else { return }
        print("[handsfree] speech registered")
        playCue(HandsFreeCue.voiceStartBuffer)
    }

    private func playCue(_ cue: AVAudioPCMBuffer?, then done: (@MainActor @Sendable () -> Void)? = nil) {
        guard let cue, engineRunning() else { return }
        player.stop()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: cue.format)
        player.scheduleBuffer(cue, at: nil, options: [], completionCallbackType: .dataPlayedBack) { _ in
            guard let done else { return }
            Task { @MainActor in done() }
        }
        player.play()
        cueOnPlayer = true
    }

    private func stopWorkingCue() {
        workingCue?.cancel()
        workingCue = nil
        guard cueOnPlayer else { return }
        cueOnPlayer = false
        player.stop()
    }

    private func resumeAfterEcho(_ echo: HandsFreeEcho, _ hooks: Hooks) async -> Bool {
        print("[handsfree] heard its own reply; resuming it")
        interruptedReply = false
        phase = .thinking
        listenWhileWorking()
        await waitForReply(hooks)
        guard !Task.isCancelled else { return false }
        if phase == .listening { return true }
        capture.endBargeIn()
        stopWorkingCue()
        let reply = hooks.latestReply()
        if let reply { lastSpokenReplyID = reply.id }
        let source = echo.complete ? echo.text : reply?.text ?? echo.text
        guard let rest = HandsFreeReplyFeed.unheard(source, after: echo.heard) else { return true }
        phase = .speaking
        do {
            guard let audio = try await hooks.speech(rest), !Task.isCancelled else { return false }
            return await speakListeningForInterruption(audio, words: rest)
        } catch {
            print("[handsfree] speech failed: \(HermesConnectionLog.reason(error))")
            if !Task.isCancelled { await playFailureCue() }
            return false
        }
    }

    private func abortTurn() {
        guard phase == .thinking, let hooks else { return }
        if hooks.isCompacting() { return holdUntilDone(hooks) }
        print("[handsfree] spoke while Hermes was working; stopping the turn")
        interruptedReply = true
        capture.endBargeIn()
        activeStream?.stop()
        activeStream = nil
        phase = .listening
        stopWorkingCue()
        aborting = Task { await hooks.stopReply() }
    }

    private func interruptPlayback() {
        guard phase == .speaking else { return }
        if let hooks, hooks.isCompacting() { return holdUntilDone(hooks) }
        print("[handsfree] interrupted by speech")
        interruptedReply = true
        activeStream?.stop()
        activeStream = nil
        playbackGeneration += 1
        queuedBuffers = 0
        player.stop()
        playerDone?.finish()
        phase = .listening
    }

    private func transcribe(_ buffers: [AVAudioPCMBuffer], with hooks: Hooks) async -> String? {
        do {
            let audio = try HandsFreeCapture.m4a(from: buffers)
            let response = try await hooks.transcribe(audio, HermesTranscription.mimeType)
            let text = response.transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        } catch {
            print("[handsfree] transcription failed: \(HermesConnectionLog.reason(error))")
            if !Task.isCancelled { await playFailureCue() }
            return nil
        }
    }

    private func waitForReply(_ hooks: Hooks) async {
        let started = Date()
        while !Task.isCancelled, phase != .listening, !hooks.isReplying(), hooks.latestReply() == nil,
              Date().timeIntervalSince(started) < 30 {
            try? await Task.sleep(for: .milliseconds(250))
        }
        while !Task.isCancelled, phase != .listening, hooks.isReplying(), Date().timeIntervalSince(started) < 900 {
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard phase != .listening else { return }
        try? await Task.sleep(for: .milliseconds(600))
    }

    private func play(_ audio: Data) async {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("handsfree-reply-\(UUID().uuidString).\(Self.fileExtension(for: audio))")
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? audio.write(to: url)) != nil, let file = try? AVAudioFile(forReading: url) else {
            print("[handsfree] could not decode \(audio.count) bytes of speech")
            return await playFailureCue()
        }
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
        guard engineRunning() else { return }
        print("[handsfree] reply audio started (whole reply)")
        defer { print("[handsfree] reply audio ended") }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = HandsFreePlaybackDone(continuation)
            playerDone = done
            player.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { _ in
                DispatchQueue.main.async { done.finish() }
            }
            player.play()
        }
        playerDone = nil
        try? await Task.sleep(for: .milliseconds(300))
    }

    private func playFailureCue() async {
        guard isOn, let cue = HandsFreeCue.failureBuffer, engineRunning() else { return }
        playbackGeneration += 1
        queuedBuffers = 0
        player.stop()
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: cue.format)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = HandsFreePlaybackDone(continuation)
            playerDone = done
            player.scheduleBuffer(cue, at: nil, options: [], completionCallbackType: .dataPlayedBack) { _ in
                DispatchQueue.main.async { done.finish() }
            }
            player.play()
        }
        playerDone = nil
        try? await Task.sleep(for: .milliseconds(300))
    }

    private static func fileExtension(for audio: Data) -> String {
        let head = [UInt8](audio.prefix(4))
        if head.starts(with: Array("RIFF".utf8)) { return "wav" }
        if head.starts(with: Array("OggS".utf8)) { return "ogg" }
        if head.starts(with: Array("fLaC".utf8)) { return "flac" }
        return "mp3"
    }

    private func startAudio() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
        try session.setActive(true)
        ComposerAudioCaptureState.shared.setCapturing(true)
        try startEngine()
    }

    private func startEngine() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        if !input.isVoiceProcessingEnabled {
            do { try input.setVoiceProcessingEnabled(true) } catch { print("[handsfree] no voice processing: \(error)") }
        }
        input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: true, duckingLevel: .min)
        if player.engine == nil { engine.attach(player) }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw BotFailure.unsupported }
        let capture = capture
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            capture.push(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    private func stopAudio() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        ComposerAudioCaptureState.shared.setCapturing(false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo
            let type = (info?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            MainActor.assumeIsolated {
                if type == .began { self?.abandonPlayback() } else if type == .ended { self?.resumeAudio() }
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                            object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumeAudio() }
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumeAudio() }
        })
    }

    private func resumeAudio() {
        guard isOn, !engine.isRunning else { return }
        abandonPlayback()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try startEngine()
            print("[handsfree] audio resumed")
        } catch {
            print("[handsfree] audio resume failed: \(error)")
        }
    }
}

@MainActor private final class HandsFreeFlag {
    var isSet = false
}

@MainActor final class HandsFreeReplyFeed {
    private var stream: HermesSpeakStream?
    private var pending = ""
    private var sent = ""
    private(set) var sentCount = 0

    func add(_ text: String) {
        sent += text
        sentCount += text.count
        if let stream { stream.send(text: text) } else { pending += text }
    }

    static func heardEstimate(sent: Int, seconds: Double) -> Int {
        min(sent, Int(seconds * 10))
    }

    static func audioFallsShort(sent: Int, seconds: Double) -> Bool {
        Double(sent) > seconds * 20
    }

    var text: String { sent }

    func unheard(after count: Int) -> String? {
        Self.unheard(sent, after: count)
    }

    static func unheard(_ sent: String, after count: Int) -> String? {
        let heard = sent.prefix(count)
        let cut = heard.lastIndex { ".!?…:\n".contains($0) }.map { heard.index(after: $0) } ?? heard.startIndex
        let rest = sent[cut...].trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }

    func attach(_ stream: HermesSpeakStream) {
        self.stream = stream
        if !pending.isEmpty { stream.send(text: pending) }
        pending = ""
    }
}

struct HandsFreeEcho: Equatable {
    let text: String
    let complete: Bool
    let heard: Int

    func isEcho(of transcript: String) -> Bool {
        let said = Self.words(transcript)
        guard said.count >= 3 else { return false }
        let characters = Array(text)
        let start = min(characters.count, max(0, heard - 150))
        let end = min(characters.count, heard * 2 + 150)
        let playing = Self.words(String(characters[start..<max(start, end)]))
        let pairs = Set(zip(playing, playing.dropFirst()).map { "\($0) \($1)" })
        let matched = zip(said, said.dropFirst()).filter { pairs.contains("\($0) \($1)") }.count
        return Double(matched) >= Double(said.count - 1) * 0.6
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }
            .map { $0.replacingOccurrences(of: "’", with: "'") }
    }
}

struct HandsFreeWAVReader {
    struct Read: Equatable {
        var pcm = Data()
        var sampleRate: Double?
    }

    private enum State: Equatable {
        case first, raw, header(Data), data(remaining: Int?), afterData, failed
    }

    private static let headerLimit = 64 * 1024
    private var state = State.first

    var failed: Bool { state == .failed }

    var isMidPiece: Bool {
        switch state {
        case .header: true
        case .data(let remaining?): remaining > 0
        default: false
        }
    }

    mutating func fail() { state = .failed }

    mutating func read(_ frame: Data) -> Read {
        let frame = Data(frame)
        if state != .raw, state != .failed, Self.startsWAV(frame) {
            guard !isMidPiece else {
                state = .failed
                return Read()
            }
            state = .header(Data())
        }
        switch state {
        case .first:
            state = .raw
            return Read(pcm: frame)
        case .raw:
            return Read(pcm: frame)
        case .afterData, .failed:
            return Read()
        case .data:
            return Read(pcm: takeData(frame))
        case .header(let head):
            return readHeader(head + frame)
        }
    }

    private static func startsWAV(_ frame: Data) -> Bool {
        let bytes = [UInt8](frame.prefix(12))
        guard bytes.starts(with: Array("RIFF".utf8)) else { return false }
        return bytes.count < 12 || Array(bytes[8..<12]) == Array("WAVE".utf8)
    }

    private mutating func takeData(_ bytes: Data) -> Data {
        guard case .data(let remaining?) = state else { return bytes }
        let taken = bytes.prefix(remaining)
        state = taken.count == remaining ? .afterData : .data(remaining: remaining - taken.count)
        return Data(taken)
    }

    private mutating func readHeader(_ head: Data) -> Read {
        let bytes = [UInt8](head)
        func field(_ offset: Int, _ size: Int) -> Int {
            (0..<size).reduce(0) { $0 | Int(bytes[offset + $1]) << (8 * $1) }
        }
        var position = 12
        var rate: Double?
        while bytes.count >= position + 8 {
            let id = String(decoding: bytes[position..<position + 4], as: UTF8.self)
            let size = field(position + 4, 4)
            if id == "fmt " {
                guard bytes.count >= position + 24 else { break }
                let encoding = field(position + 8, 2), channels = field(position + 10, 2)
                let sampleRate = field(position + 12, 4), bits = field(position + 22, 2)
                guard encoding == 1, channels == 1, bits == 16, sampleRate > 0 else {
                    state = .failed
                    return Read()
                }
                rate = Double(sampleRate)
            } else if id == "data" {
                guard rate != nil || Self.formatSeen(in: bytes, before: position) else {
                    state = .failed
                    return Read()
                }
                state = .data(remaining: size == 0 || size == 0xFFFF_FFFF ? nil : size)
                let pcm = takeData(Data(bytes[(position + 8)...]))
                return Read(pcm: pcm, sampleRate: rate ?? Self.rate(in: bytes))
            }
            position += 8 + size + (size & 1)
        }
        state = head.count > Self.headerLimit ? .failed : .header(head)
        return Read()
    }

    private static func formatSeen(in bytes: [UInt8], before end: Int) -> Bool { rate(in: Array(bytes[..<end])) != nil }

    private static func rate(in bytes: [UInt8]) -> Double? {
        var position = 12
        while bytes.count >= position + 24 {
            let size = (0..<4).reduce(0) { $0 | Int(bytes[position + 4 + $1]) << (8 * $1) }
            if Array(bytes[position..<position + 4]) == Array("fmt ".utf8) {
                return Double((0..<4).reduce(0) { $0 | Int(bytes[position + 12 + $1]) << (8 * $1) })
            }
            position += 8 + size + (size & 1)
        }
        return nil
    }
}

struct HandsFreePCM {
    let format: AVAudioFormat
    private var carry = Data()

    init?(sampleRate: Double) {
        guard sampleRate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return nil }
        self.format = format
    }

    mutating func buffer(appending chunk: Data) -> AVAudioPCMBuffer? {
        carry.append(chunk)
        let frames = carry.count / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let samples = buffer.floatChannelData?[0] else { return nil }
        carry.withUnsafeBytes { raw in
            for frame in 0..<frames {
                samples[frame] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: frame * 2, as: Int16.self))) / 32_768
            }
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        carry = carry.count.isMultiple(of: 2) ? Data() : Data(carry.suffix(1))
        return buffer
    }
}

struct HandsFreeCue {
    struct Note {
        let hertz: Double
        let seconds: Double
    }

    static let sampleRate = 24_000.0
    static let failure = HandsFreeCue(notes: [Note(hertz: 660, seconds: 0.12), Note(hertz: 440, seconds: 0.18)], peak: 0.25, decays: false)
    static let working = HandsFreeCue(notes: [Note(hertz: 587, seconds: 0.09)], peak: 0.07, decays: true)
    static let voiceStart = HandsFreeCue(notes: [Note(hertz: 660, seconds: 0.05), Note(hertz: 880, seconds: 0.05)], peak: 0.1, decays: true)
    static let voiceEnd = HandsFreeCue(notes: [Note(hertz: 880, seconds: 0.05), Note(hertz: 660, seconds: 0.05)], peak: 0.1, decays: true)
    static let callStart = HandsFreeCue(notes: [Note(hertz: 523, seconds: 0.08), Note(hertz: 659, seconds: 0.08), Note(hertz: 784, seconds: 0.12)], peak: 0.15, decays: true)
    static let callEnd = HandsFreeCue(notes: [Note(hertz: 784, seconds: 0.08), Note(hertz: 659, seconds: 0.08), Note(hertz: 523, seconds: 0.12)], peak: 0.15, decays: true)
    static let failureBuffer = failure.buffer()
    static let workingBuffer = working.buffer()
    static let voiceStartBuffer = voiceStart.buffer()
    static let voiceEndBuffer = voiceEnd.buffer()
    static let callStartBuffer = callStart.buffer()
    static let callEndBuffer = callEnd.buffer()

    let notes: [Note]
    let peak: Float
    let decays: Bool

    var seconds: TimeInterval { notes.reduce(0) { $0 + $1.seconds } }

    func samples() -> [Float] {
        let fade = Int(Self.sampleRate * 0.008)
        return notes.flatMap { note -> [Float] in
            let count = Int(Self.sampleRate * note.seconds)
            return (0..<count).map { frame in
                let edge = min(frame, count - 1 - frame)
                let ramp = min(1, Double(edge) / Double(fade))
                let decay = decays ? exp(-3 * Double(frame) / Double(count)) : 1
                let tone = sin(2 * Double.pi * note.hertz * Double(frame) / Self.sampleRate)
                return peak * Float(ramp * decay * tone)
            }
        }
    }

    private func buffer() -> AVAudioPCMBuffer? {
        let samples = samples()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        for (index, sample) in samples.enumerated() { channel[index] = sample }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    static func workingCueIsDue(toolStarted: Bool, sinceCue: TimeInterval?, sinceSent: TimeInterval) -> Bool {
        guard let sinceCue else { return toolStarted || sinceSent >= 5 }
        return sinceCue >= (toolStarted ? 3 : 5)
    }
}

@MainActor
private final class HandsFreePlaybackDone {
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}

final class HandsFreeCapture: @unchecked Sendable {
    enum Outcome { case speech([AVAudioPCMBuffer]), cancelled }

    private static let prerollBuffers = 8
    private let lock = NSLock()
    private var armed = false
    private var muted = false
    private var result: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var onSpeechStart: (@Sendable () -> Void)?
    private var onVoice: (@Sendable () -> Void)?
    private var voiceAnnounced = false
    private var mode = HandsFreeListening.forRequest
    private var speechStartedAt: Date?
    private var detector = HandsFreeSilenceDetector(.forRequest)
    private let voice = HandsFreeVoiceClassifier()
    private var preroll: [AVAudioPCMBuffer] = []
    private var take: [AVAudioPCMBuffer] = []

    func arm(_ mode: HandsFreeListening, onSpeechStart: (@Sendable () -> Void)?) {
        lock.withLock {
            armed = true
            result = nil
            self.onSpeechStart = onSpeechStart
            self.mode = mode
            restartTake()
        }
    }

    private func restartTake() {
        detector = HandsFreeSilenceDetector(mode)
        speechStartedAt = nil
        voiceAnnounced = false
        preroll = []
        take = []
    }

    func onVoiceStart(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { onVoice = handler }
    }

    func setMuted(_ muted: Bool) {
        lock.withLock {
            self.muted = muted
            if muted { restartTake() }
        }
    }

    private func voiceConfirmed() -> Bool {
        guard let speechStartedAt else { return false }
        return voice.heardVoice(since: speechStartedAt.addingTimeInterval(-1.5))
    }

    func endBargeIn() {
        lock.withLock {
            guard armed else { return }
            onSpeechStart = nil
            mode = .forRequest
            if !detector.heardSpeech { detector = HandsFreeSilenceDetector(.forRequest) }
        }
    }

    func outcome() async -> Outcome {
        await withCheckedContinuation { continuation in
            let ready: Outcome? = lock.withLock {
                if let result {
                    self.result = nil
                    return result
                }
                self.continuation?.resume(returning: .cancelled)
                self.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func cancel() { finish(.cancelled) }

    func push(_ buffer: AVAudioPCMBuffer) {
        let decibels = Self.decibels(of: buffer)
        let now = Date()
        typealias Callback = (@Sendable () -> Void)?
        let (verdict, speechStarted, voiceStarted): (HandsFreeSilenceDetector.Verdict?, Callback, Callback) = lock.withLock {
            guard armed, !muted, let copy = Self.copy(buffer) else { return (nil, nil, nil) }
            voice.analyze(copy)
            var verdict = detector.push(decibels: decibels, voiceAt: voice.lastVoice(), now: now)
            if detector.heardSpeech {
                if speechStartedAt == nil { speechStartedAt = now }
                take.append(copy)
            } else {
                preroll.append(copy)
                if preroll.count > Self.prerollBuffers { preroll.removeFirst() }
            }
            if verdict == .endOfSpeech, !voiceConfirmed() {
                print("[handsfree] ignored a sound that was not a voice")
                restartTake()
                verdict = .keepListening
            }
            let confirmed = detector.heardSpeech && voiceConfirmed()
            let voiceStarted = confirmed && !voiceAnnounced ? onVoice : nil
            if confirmed { voiceAnnounced = true }
            guard let onSpeechStart, confirmed else { return (verdict, nil, voiceStarted) }
            self.onSpeechStart = nil
            return (verdict, onSpeechStart, voiceStarted)
        }
        speechStarted?()
        voiceStarted?()
        switch verdict {
        case .endOfSpeech?: finish(.speech(lock.withLock { preroll + take }))
        case .keepListening?, nil: break
        }
    }

    private func finish(_ outcome: Outcome) {
        let waiting: CheckedContinuation<Outcome, Never>? = lock.withLock {
            armed = false
            onSpeechStart = nil
            if let continuation {
                self.continuation = nil
                return continuation
            }
            result = outcome
            return nil
        }
        waiting?.resume(returning: outcome)
    }

    private static func decibels(of buffer: AVAudioPCMBuffer) -> Float? {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return nil }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        return rms > 0 ? 20 * log10(rms) : -160
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let source = buffer.floatChannelData,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let target = copy.floatChannelData else { return nil }
        copy.frameLength = buffer.frameLength
        let channels = buffer.format.isInterleaved ? 1 : Int(buffer.format.channelCount)
        let samples = Int(buffer.frameLength) * (buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1)
        for channel in 0..<channels { target[channel].update(from: source[channel], count: samples) }
        return copy
    }

    static func m4a(from buffers: [AVAudioPCMBuffer]) throws -> Data {
        guard let format = buffers.first?.format else { return Data() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("handsfree-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 64_000,
            ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            for buffer in buffers { try file.write(from: buffer) }
        }
        return try Data(contentsOf: url)
    }
}

enum HandsFreeListening { case forRequest, overReply, whileWorking }

struct HandsFreeSilenceDetector {
    enum Verdict { case keepListening, endOfSpeech }

    static let speakingDecibels: Float = -40
    static let pauseAfterSpeech: TimeInterval = 1.4
    static let pauseAfterVoice: TimeInterval = 2
    static let longestTake: TimeInterval = 300

    let speechDecibels: Float
    let onset: TimeInterval

    private var firstSpeechAt: Date?
    private var loudSince: Date?
    private var lastSpeechAt: Date?
    var heardSpeech: Bool { lastSpeechAt != nil }

    init(_ mode: HandsFreeListening) {
        speechDecibels = mode == .overReply ? -30 : Self.speakingDecibels
        onset = mode == .overReply ? 0.35 : 0.1
    }

    mutating func push(decibels: Float?, voiceAt: Date?, now: Date) -> Verdict {
        let threshold = heardSpeech ? Self.speakingDecibels : speechDecibels
        let loud = decibels.map { $0.isFinite && $0 > threshold } ?? false
        if loud {
            if loudSince == nil { loudSince = now }
            if heardSpeech || now.timeIntervalSince(loudSince ?? now) >= onset { lastSpeechAt = now }
        } else {
            loudSince = nil
        }
        if let lastSpeechAt {
            let firstSpeechAt = firstSpeechAt ?? now
            self.firstSpeechAt = firstSpeechAt
            let voiceSince = max(voiceAt ?? firstSpeechAt, firstSpeechAt)
            let quiet = now.timeIntervalSince(lastSpeechAt) >= Self.pauseAfterSpeech
            let voiceless = now.timeIntervalSince(voiceSince) >= Self.pauseAfterVoice
            let tooLong = now.timeIntervalSince(firstSpeechAt) >= Self.longestTake
            return quiet || voiceless || tooLong ? .endOfSpeech : .keepListening
        }
        return .keepListening
    }
}

final class HandsFreeVoiceClassifier: NSObject, SNResultsObserving, @unchecked Sendable {
    private static let voiceLabels: Set<String> = ["speech", "whispering", "shout", "yell"]
    private static let minimumConfidence = 0.5

    private let queue = DispatchQueue(label: "handsfree.voice-classifier")
    private let lock = NSLock()
    private var unavailable = false
    private var lastVoiceAt: Date?
    private var analyzer: SNAudioStreamAnalyzer?
    private var format: AVAudioFormat?
    private var framePosition: AVAudioFramePosition = 0

    func analyze(_ buffer: AVAudioPCMBuffer) {
        queue.async { [self] in
            if format != buffer.format { start(with: buffer.format) }
            guard let analyzer else { return }
            analyzer.analyze(buffer, atAudioFramePosition: framePosition)
            framePosition += AVAudioFramePosition(buffer.frameLength)
        }
    }

    func lastVoice() -> Date? {
        lock.withLock { unavailable ? Date() : lastVoiceAt }
    }

    func heardVoice(since date: Date) -> Bool {
        lock.withLock { unavailable || (lastVoiceAt.map { $0 >= date } ?? false) }
    }

    private func start(with format: AVAudioFormat) {
        self.format = format
        framePosition = 0
        lock.withLock { unavailable = false }
        let analyzer = SNAudioStreamAnalyzer(format: format)
        do {
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            if let shortest = Self.shortestWindow(request.windowDurationConstraint) {
                request.windowDuration = shortest
            }
            request.overlapFactor = 0.75
            try analyzer.add(request, withObserver: self)
            self.analyzer = analyzer
        } catch {
            print("[handsfree] voice classifier unavailable: \(error)")
            self.analyzer = nil
            lock.withLock { unavailable = true }
        }
    }

    private static func shortestWindow(_ constraint: SNTimeDurationConstraint) -> CMTime? {
        switch constraint {
        case .enumeratedDurations(let durations):
            return durations.min()
        case .durationRange(let range):
            return range.start
        @unknown default:
            return nil
        }
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult,
              result.classifications.contains(where: {
                  Self.voiceLabels.contains($0.identifier) && $0.confidence >= Self.minimumConfidence
              }) else { return }
        lock.withLock { lastVoiceAt = Date() }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        print("[handsfree] voice classifier failed: \(error)")
        lock.withLock { unavailable = true }
    }
}
