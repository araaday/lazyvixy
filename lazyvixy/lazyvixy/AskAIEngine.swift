//
//  AskAIEngine.swift
//  lazyvixy
//

import AppKit
import AVFoundation
import os

private let askLog = Logger(subsystem: "lazyvixy.lazyvixy", category: "AskAI")

enum AskAIPhase: Equatable {
    case idle
    case connecting
    case listening
    case speaking
    case error(String)

    var label: String {
        switch self {
        case .idle: return "ready"
        case .connecting: return "connecting"
        case .listening: return "listening"
        case .speaking: return "speaking"
        case let .error(msg):
            return msg.lowercased().contains("key") ? "needs key" : "error"
        }
    }

    var isWorking: Bool {
        switch self {
        case .connecting, .speaking: return true
        default: return false
        }
    }
}

/// Runs a single persistent Gemini Live voice + vision session while Ask AI
/// mode is on. Greets the user on start, listens continuously via microphone,
/// and streams lightweight screen frames with the live cursor position marked
/// so it always knows what the user is pointing at.
@MainActor
final class AskAIEngine {
    var onPhase: (AskAIPhase) -> Void = { _ in }
    var onMessage: (String) -> Void = { _ in }
    var onRequestStop: () -> Void = {}

    private(set) var isActive = false
    private var phase: AskAIPhase = .idle {
        didSet {
            guard phase != oldValue else { return }
            onPhase(phase)
        }
    }

    private let audio = LiveAudioPlayer()
    private let client = GeminiLiveClient()
    private var sessionTask: Task<Void, Never>?
    private var screenFeedTask: Task<Void, Never>?
    private var latestPointer: CGPoint?
    private var seenToolCallIDs = Set<String>()
    private var recentToolRuns: [String: Date] = [:]

    init() {
        audio.onMicAudio = { [weak self] pcm in
            self?.client.sendAudio(pcm)
        }
        audio.onSpeakingChanged = { [weak self] speaking in
            guard let self, self.isActive else { return }
            if case .error = self.phase { return }
            self.phase = speaking ? .speaking : .listening
        }

        client.onAudio = { [weak self] pcm, sampleRate in
            self?.audio.enqueue(pcm16Data: pcm, sampleRate: sampleRate)
        }
        client.onTurnComplete = { [weak self] in
            self?.audio.markTurnComplete()
        }
        client.onInterrupted = { [weak self] in
            self?.audio.interruptPlayback()
        }
        client.onToolCalls = { [weak self] calls in
            self?.handleToolCalls(calls)
        }
        client.onDisconnected = { [weak self] error, shouldReconnect in
            guard let self, self.isActive else { return }
            self.screenFeedTask?.cancel()
            self.screenFeedTask = nil
            if shouldReconnect {
                self.startSession(greet: false)
            } else if let error {
                self.audio.stop()
                self.fail(error)
            } else {
                self.startSession(greet: false)
            }
        }
    }

    func updatePointer(_ point: CGPoint) {
        latestPointer = point
    }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active

        if active {
            onMessage("")
            startSession(greet: true)
        } else {
            tearDown()
            phase = .idle
            onMessage("")
        }
    }

    private func tearDown() {
        sessionTask?.cancel()
        sessionTask = nil
        screenFeedTask?.cancel()
        screenFeedTask = nil
        client.disconnect()
        audio.stop()
        latestPointer = nil
        seenToolCallIDs.removeAll()
        recentToolRuns.removeAll()
    }

    private func startSession(greet: Bool) {
        sessionTask?.cancel()
        screenFeedTask?.cancel()
        screenFeedTask = nil

        guard let key = GeminiKeychain.load() else {
            phase = .error("Add your Gemini API key in the notch panel")
            onMessage("Open the notch panel and paste your Gemini API key")
            return
        }

        phase = .connecting
        onMessage("")

        sessionTask = Task { [weak self] in
            guard let self else { return }
            do {
                if greet {
                    AILogger.reset()
                }
                AILogger.log("startSession greet=\(greet)")

                let micAllowed = await self.ensureMicPermission()
                try Task.checkCancellation()
                AILogger.log("micAllowed=\(micAllowed)")

                if !micAllowed {
                    self.onMessage("Allow Microphone in Privacy & Security to talk to AI")
                }

                // Start the audio engine BEFORE greeting so the speaker is
                // ready the instant Gemini streams its first PCM chunk. Keep
                // the mic gated during the initial greeting so mic packets
                // never race or interrupt `clientContent`.
                try self.audio.start(enableMic: micAllowed, startMicMuted: greet)
                try Task.checkCancellation()

                try await self.connectWithFallback(apiKey: key, greet: false)
                try Task.checkCancellation()

                self.phase = .listening
                if greet {
                    await self.client.sendGreeting()
                    // Safety unmute in case the greeting yields no audio within 2.5s.
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(2500))
                        guard let self, self.isActive, self.phase != .speaking else { return }
                        self.audio.setMicMuted(false)
                    }
                }
                self.startScreenFeed(delayInitial: greet)
            } catch is CancellationError {
                // Mode was toggled off while connecting.
            } catch {
                AILogger.log("startSession error: \(error.localizedDescription)")
                self.tearDown()
                self.fail(error)
            }
        }
    }

    private func connectWithFallback(apiKey: String, greet: Bool) async throws {
        var lastError: Error = GeminiLiveError.connection("No available Gemini Live model")

        for model in Self.models {
            if Task.isCancelled { throw CancellationError() }
            do {
                try await client.connect(
                    model: model,
                    voice: Self.voiceName,
                    apiKey: apiKey,
                    greet: greet
                )
                return
            } catch {
                lastError = error
                if let liveError = error as? GeminiLiveError,
                   liveError.isModelRejection {
                    continue
                }
                throw error
            }
        }

        throw lastError
    }

    /// Streams sharp screen frames with a magnified Retina loupe around the
    /// cursor. Sends an updated frame promptly whenever the cursor moves to a
    /// new spot (> 40 pt, throttled to ~0.75 s) and refreshes every 2 s while
    /// still, pausing while Gemini is speaking so video never interrupts voice.
    private func startScreenFeed(delayInitial: Bool) {
        screenFeedTask?.cancel()
        screenFeedTask = Task { [weak self] in
            if delayInitial {
                try? await Task.sleep(for: .milliseconds(1600))
            }
            var warnedScreen = false
            var lastSentAt = Date.distantPast
            var lastSentPointer: CGPoint?

            while !Task.isCancelled {
                guard let self, self.isActive else { return }

                if self.phase == .speaking {
                    try? await Task.sleep(for: .milliseconds(350))
                    continue
                }

                let now = Date()
                let pointer = Self.currentCursorCGPoint()
                let movedDistance = lastSentPointer.map {
                    hypot(pointer.x - $0.x, pointer.y - $0.y)
                } ?? 1_000
                let elapsed = now.timeIntervalSince(lastSentAt)
                let shouldSend = (movedDistance >= 40 && elapsed >= 0.75) || elapsed >= 2.0

                guard shouldSend else {
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }

                do {
                    let jpeg = try await ScreenRegionCapture.captureLiveFrame(
                        pointer: pointer
                    )
                    try Task.checkCancellation()
                    self.client.sendVideoFrame(jpeg)
                    lastSentAt = Date()
                    lastSentPointer = pointer
                } catch is CancellationError {
                    return
                } catch ScreenRegionCaptureError.permissionDenied {
                    if !warnedScreen {
                        warnedScreen = true
                        self.onMessage("Allow Screen Recording so AI can see what you point at")
                    }
                    try? await Task.sleep(for: .seconds(4))
                    continue
                } catch {
                    // Ignore transient capture hiccups; try again next tick.
                }

                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func ensureMicPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    private static func currentCursorCGPoint() -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 956
        let loc = NSEvent.mouseLocation
        return CGPoint(x: loc.x, y: primaryHeight - loc.y)
    }

    private static var models: [String] {
        if let override = UserDefaults.standard.string(
            forKey: "lazyvixy.geminiModel"
        ), !override.isEmpty {
            return [override]
        }
        return [
            "gemini-4-live",
            "gemini-3.8-live",
            "gemini-3.1-flash-live-preview",
        ]
    }

    private static var voiceName: String {
        if let override = UserDefaults.standard.string(
            forKey: "lazyvixy.geminiVoice"
        ), !override.isEmpty {
            return override
        }
        return "Kore"
    }

    private func handleToolCalls(_ calls: [GeminiToolCall]) {
        Task { @MainActor [weak self] in
            guard let self, self.isActive else { return }
            let pointer = Self.currentCursorCGPoint()
            var responses: [GeminiToolResponse] = []
            let now = Date()

            // Prune stale deduplication entries.
            self.recentToolRuns = self.recentToolRuns.filter {
                now.timeIntervalSince($0.value) < 5.0
            }

            // If Gemini emits both `press_shortcut("cmd+t")` and a URL/search
            // tool in the same batch, skip `cmd+t` because opening a URL
            // already creates a new tab in macOS browsers.
            let batchOpensTab = calls.contains {
                $0.name == "open_url" || $0.name == "web_search" || $0.name == "play_youtube"
            }

            for call in calls {
                if self.seenToolCallIDs.contains(call.id) {
                    AILogger.log("tool deduped (same id): \(call.name)")
                    responses.append(GeminiToolResponse(
                        id: call.id,
                        name: call.name,
                        response: ["ok": true, "message": "Already done"]
                    ))
                    continue
                }
                self.seenToolCallIDs.insert(call.id)

                if call.name == "press_shortcut",
                   let shortcut = (call.args["shortcut"] as? String)?.lowercased(),
                   (shortcut == "cmd+t" || shortcut == "new_tab"),
                   batchOpensTab || self.recentlyOpenedTab(at: now) {
                    AILogger.log("tool skipped redundant cmd+t")
                    responses.append(GeminiToolResponse(
                        id: call.id,
                        name: call.name,
                        response: ["ok": true, "message": "Tab already opened"]
                    ))
                    continue
                }

                let signature = Self.toolSignature(for: call)
                let window = Self.dedupeWindow(for: call)
                if window > 0,
                   let lastRun = self.recentToolRuns[signature],
                   now.timeIntervalSince(lastRun) < window {
                    AILogger.log("tool deduped (\(String(format: "%.2fs", now.timeIntervalSince(lastRun)))): \(signature)")
                    responses.append(GeminiToolResponse(
                        id: call.id,
                        name: call.name,
                        response: ["ok": true, "message": "Already performed"]
                    ))
                    continue
                }

                self.recentToolRuns[signature] = now
                if call.name == "open_url" || call.name == "web_search" || call.name == "play_youtube" {
                    self.recentToolRuns["__opened_tab__"] = now
                }

                let outcome = await VoiceCommandExecutor.execute(
                    call,
                    pointer: pointer,
                    onVideoFrame: { [weak self] jpeg in
                        self?.client.sendVideoFrame(jpeg)
                    },
                    onStopAI: { [weak self] in
                        self?.onRequestStop()
                    }
                )
                AILogger.log("tool executed: \(signature) -> \(outcome.summary)")
                self.onMessage(outcome.summary)
                responses.append(outcome.response)
            }
            if self.isActive {
                self.client.sendToolResponses(responses)
            }
        }
    }

    private func recentlyOpenedTab(at now: Date) -> Bool {
        guard let last = recentToolRuns["__opened_tab__"] else { return false }
        return now.timeIntervalSince(last) < 2.5
    }

    private static func dedupeWindow(for call: GeminiToolCall) -> TimeInterval {
        switch call.name {
        case "open_url", "web_search", "play_youtube", "open_app", "quit_app":
            return 2.5
        case "press_shortcut":
            let shortcut = (call.args["shortcut"] as? String ?? "").lowercased()
            return (shortcut == "cmd+t" || shortcut == "new_tab") ? 2.5 : 0.0
        case "click_pointer", "click_at":
            return 0.9
        default:
            return 0.0
        }
    }

    private static func toolSignature(for call: GeminiToolCall) -> String {
        let sortedArgs = call.args.keys.sorted().map { key in
            "\(key)=\(String(describing: call.args[key] ?? "").lowercased())"
        }.joined(separator: "&")
        return "\(call.name)?\(sortedArgs)"
    }

    private func fail(_ error: Error, hint: String? = nil) {
        let message = (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
        askLog.error("AskAI failed: \(message, privacy: .public)")
        onMessage(hint ?? message)
        phase = .error(message)
    }
}
