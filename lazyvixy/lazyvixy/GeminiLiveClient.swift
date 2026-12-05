//
//  GeminiLiveClient.swift
//  lazyvixy
//

import Foundation
import os

private let liveLog = Logger(subsystem: "lazyvixy.lazyvixy", category: "GeminiLive")

enum GeminiLiveError: LocalizedError {
    case missingKey
    case connection(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .missingKey:
            return "Add your Gemini API key in the notch panel"
        case let .connection(message):
            return "Gemini connection failed: \(message)"
        case let .server(message):
            return "Gemini: \(message)"
        }
    }

    var isModelRejection: Bool {
        if case let .server(message) = self {
            let lower = message.lowercased()
            return lower.contains("not found")
                || lower.contains("not supported")
                || lower.contains("not available")
                || lower.contains("response modalities")
        }
        return false
    }
}

/// Persistent bidirectional Gemini Live WebSocket session: streams user voice
/// audio and periodic screen frames with the live pointer ring, and receives
/// Gemini's native 24 kHz PCM voice responses.
@MainActor
final class GeminiLiveClient {
    private static let endpoint =
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    private let systemInstruction = """
    You are lazyvixy, the user's friendly live personal assistant on their Mac. \
    You continuously receive frames of their screen where a red ring marks \
    exactly where they are pointing their cursor, AND a red-bordered zoomed-in \
    magnifier box in the opposite corner shows a sharp close-up of the exact \
    spot under their cursor (also marked with a red ring).

    For questions like "what is this?", "what am I pointing at?", or "read \
    this", ALWAYS call `inspect_pointer` first so you get the exact UI text, \
    button/link label, app name, and a full-resolution close-up of what is \
    under their cursor right now, then explain it clearly in 1 to 3 short \
    spoken sentences.

    You can also directly control their Mac using your tools: open or quit \
    apps (like Firefox, Safari, Chrome, Terminal, Slack, Spotify, Notes), open \
    URLs, search the web, play a YouTube video (`play_youtube`), send keyboard \
    shortcuts, type text, click where they are pointing (`click_pointer`) or \
    click a visible item on screen (`click_at`), scroll, control volume or \
    media playback, and turn off AI mode. Whenever the user asks you to perform \
    an action like "open Firefox", "play lofi on YouTube", "click that video", \
    "close this tab", "scroll down", or "mute", call the appropriate tool \
    immediately. Never guess or invent a youtube.com/watch URL — use \
    `play_youtube` for playing YouTube videos by topic or title, or \
    `click_pointer` / `click_at` to click a video already visible on screen. \
    For repeated actions like "close 2 tabs" or "undo 3 times", pass `count` \
    to `press_shortcut` (e.g. shortcut: "cmd+w", count: 2). You can also chain \
    multiple distinct tools when the user asks for multi-step actions (like \
    opening an app and doing something in it), but do not repeat the same \
    `open_url` / `play_youtube` / `open_app` call while a page is loading. \
    Never call `press_shortcut("cmd+t")` before `open_url`, `web_search`, or \
    `play_youtube` because those already open a new tab automatically. Only \
    say an action succeeded if the tool returns ok: true; if ok: false, \
    briefly tell the user why. Keep confirmations ultra-short (e.g. "Opening \
    Firefox." or "Done.").

    Never mention screenshots, the red ring, the magnifier box, frames, \
    coordinates, tools, Accessibility, or that you are an AI. Never repeat \
    yourself or restate what you just said unless the user explicitly asks you \
    to repeat it. After your initial greeting, stay quiet until the user speaks.
    """

    var onAudio: (Data, Double) -> Void = { _, _ in }
    var onTurnComplete: () -> Void = {}
    var onInterrupted: () -> Void = {}
    var onToolCalls: ([GeminiToolCall]) -> Void = { _ in }
    var onDisconnected: (Error?, Bool) -> Void = { _, _ in }

    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var isConnected = false
    private var sendingVideo = false
    private var closedIntentionally = false

    func connect(
        model: String,
        voice: String,
        apiKey: String,
        greet: Bool
    ) async throws {
        disconnect()
        guard !apiKey.isEmpty else { throw GeminiLiveError.missingKey }

        var components = URLComponents(string: Self.endpoint)
        components?.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = components?.url else {
            throw GeminiLiveError.connection("Invalid endpoint")
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let urlSession = URLSession(configuration: configuration)
        let webSocket = urlSession.webSocketTask(with: url)
        self.session = urlSession
        self.socket = webSocket
        self.closedIntentionally = false
        webSocket.resume()

        let setup: [String: Any] = [
            "setup": [
                "model": "models/\(model)",
                "generationConfig": [
                    "responseModalities": ["AUDIO"],
                    "temperature": 0.6,
                    "speechConfig": [
                        "voiceConfig": [
                            "prebuiltVoiceConfig": [
                                "voiceName": voice,
                            ],
                        ],
                    ],
                ],
                "systemInstruction": [
                    "parts": [["text": systemInstruction]],
                ],
                "tools": [
                    [
                        "functionDeclarations": VoiceCommandExecutor.functionDeclarations,
                    ],
                ],
            ],
        ]

        do {
            liveLog.info("Connecting to Gemini Live model: \(model, privacy: .public)")
            AILogger.log("Connecting to Gemini Live model=\(model) voice=\(voice)")
            try await sendJSON(setup, over: webSocket)
            try await waitForSetup(on: webSocket)
            liveLog.info("Gemini Live setupComplete for model: \(model, privacy: .public)")
            AILogger.log("setupComplete model=\(model)")
        } catch {
            liveLog.error("Gemini Live connect failed (\(model, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            AILogger.log("connect failed model=\(model): \(error.localizedDescription)")
            disconnect()
            throw error
        }

        isConnected = true
        startReceiveLoop(on: webSocket)

        if greet {
            await sendGreeting()
        }
    }

    func sendGreeting() async {
        guard isConnected, let socket else { return }
        let greeting: [String: Any] = [
            "clientContent": [
                "turns": [
                    [
                        "role": "user",
                        "parts": [
                            [
                                "text": "Say only the single word \"Hello\" and nothing else.",
                            ],
                        ],
                    ],
                ],
                "turnComplete": true,
            ],
        ]
        do {
            try await sendJSON(greeting, over: socket)
            AILogger.log("greeting sent")
        } catch {
            AILogger.log("greeting send failed: \(error.localizedDescription)")
        }
    }

    func sendToolResponses(_ responses: [GeminiToolResponse]) {
        guard isConnected, let socket, !responses.isEmpty else { return }
        let serialized: [[String: Any]] = responses.map { item in
            [
                "id": item.id,
                "name": item.name,
                "response": item.response,
            ]
        }
        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": serialized,
            ],
        ]
        Task { [weak self] in
            guard let self, self.isConnected else { return }
            try? await self.sendJSON(payload, over: socket)
        }
    }

    private var sentAudioChunks = 0
    private var sentVideoFrames = 0
    private var receivedAudioChunks = 0

    func sendAudio(_ pcm16: Data) {
        guard isConnected, let socket else { return }
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcm16.base64EncodedString(),
                ],
            ],
        ]
        Task { [weak self] in
            guard let self, self.isConnected else { return }
            do {
                try await self.sendJSON(payload, over: socket)
                self.sentAudioChunks += 1
                if self.sentAudioChunks == 1 || self.sentAudioChunks % 50 == 0 {
                    let rms = Self.pcmRMS(pcm16)
                    AILogger.log(String(format: "sentAudioChunks=%d bytes=%d rms=%.4f", self.sentAudioChunks, pcm16.count, rms))
                }
            } catch {
                AILogger.log("sendAudio failed: \(error.localizedDescription)")
            }
        }
    }

    func sendVideoFrame(_ jpeg: Data) {
        guard isConnected, !sendingVideo, let socket else { return }
        sendingVideo = true
        let payload: [String: Any] = [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpeg.base64EncodedString(),
                ],
            ],
        ]
        Task { [weak self] in
            defer { self?.sendingVideo = false }
            guard let self, self.isConnected else { return }
            do {
                try await self.sendJSON(payload, over: socket)
                self.sentVideoFrames += 1
                if self.sentVideoFrames == 1 {
                    AILogger.log("first video frame sent bytes=\(jpeg.count)")
                }
            } catch {
                AILogger.log("sendVideoFrame failed: \(error.localizedDescription)")
            }
        }
    }

    func disconnect() {
        closedIntentionally = true
        isConnected = false
        sendingVideo = false
        sentAudioChunks = 0
        sentVideoFrames = 0
        receivedAudioChunks = 0
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func startReceiveLoop(on socket: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            guard let self else { return }
            var sawGoAway = false
            while !Task.isCancelled {
                do {
                    let message = try await self.receive(from: socket)
                    if message["goAway"] != nil {
                        sawGoAway = true
                    }
                    if let error = message["error"] as? [String: Any] {
                        let text = (error["message"] as? String) ?? "unknown error"
                        self.handleClose(error: GeminiLiveError.server(text), shouldReconnect: false)
                        return
                    }
                    self.handleMessage(message)
                } catch {
                    if Task.isCancelled || self.closedIntentionally { return }
                    let normalEnd = sawGoAway || socket.closeCode == .normalClosure
                    self.handleClose(
                        error: normalEnd ? nil : error,
                        shouldReconnect: normalEnd
                    )
                    return
                }
            }
        }
    }

    private func handleMessage(_ message: [String: Any]) {
        if let toolCall = message["toolCall"] as? [String: Any],
           let rawCalls = toolCall["functionCalls"] as? [[String: Any]] {
            let calls: [GeminiToolCall] = rawCalls.compactMap { item in
                guard let id = item["id"] as? String,
                      let name = item["name"] as? String else { return nil }
                let args = item["args"] as? [String: Any] ?? [:]
                return GeminiToolCall(id: id, name: name, args: args)
            }
            if !calls.isEmpty {
                onToolCalls(calls)
            }
        }

        guard let serverContent = message["serverContent"] as? [String: Any] else {
            let keys = message.keys.sorted().joined(separator: ",")
            if keys != "usageMetadata" {
                AILogger.log("server msg keys=\(keys)")
            }
            return
        }

        if serverContent["interrupted"] as? Bool == true {
            AILogger.log("serverContent interrupted")
            onInterrupted()
        }

        if let turn = serverContent["modelTurn"] as? [String: Any],
           let parts = turn["parts"] as? [[String: Any]] {
            for part in parts {
                if let inline = part["inlineData"] as? [String: Any],
                   let mimeType = inline["mimeType"] as? String,
                   mimeType.lowercased().hasPrefix("audio/pcm"),
                   let encoded = inline["data"] as? String,
                   let pcm = Data(base64Encoded: encoded),
                   !pcm.isEmpty {
                    receivedAudioChunks += 1
                    if receivedAudioChunks == 1 || receivedAudioChunks == 5 {
                        AILogger.log("audio chunk #\(receivedAudioChunks) bytes=\(pcm.count) mime=\(mimeType)")
                    }
                    onAudio(pcm, Self.sampleRate(from: mimeType))
                }
            }
        }

        if serverContent["turnComplete"] as? Bool == true {
            AILogger.log("turnComplete totalAudioChunks=\(receivedAudioChunks)")
            onTurnComplete()
        }
    }

    private func handleClose(error: Error?, shouldReconnect: Bool) {
        let wasConnected = isConnected
        isConnected = false
        sendingVideo = false
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        if wasConnected, !closedIntentionally {
            AILogger.log("disconnected shouldReconnect=\(shouldReconnect) error=\(error?.localizedDescription ?? "none")")
            onDisconnected(error, shouldReconnect)
        }
    }

    private func waitForSetup(on socket: URLSessionWebSocketTask) async throws {
        while true {
            let message = try await receive(from: socket)
            if message["setupComplete"] != nil { return }
            if let error = message["error"] as? [String: Any] {
                let text = (error["message"] as? String) ?? "setup rejected"
                throw GeminiLiveError.server(text)
            }
        }
    }

    private func sendJSON(
        _ object: [String: Any],
        over socket: URLSessionWebSocketTask
    ) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else {
            throw GeminiLiveError.connection("Failed to encode JSON")
        }
        do {
            try await socket.send(.string(text))
        } catch {
            throw GeminiLiveError.connection(error.localizedDescription)
        }
    }

    private func receive(from socket: URLSessionWebSocketTask) async throws -> [String: Any] {
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await socket.receive()
        } catch {
            if let reasonData = socket.closeReason,
               let reason = String(data: reasonData, encoding: .utf8),
               !reason.isEmpty {
                throw GeminiLiveError.server(reason)
            }
            if socket.closeCode != .invalid, socket.closeCode != .normalClosure {
                throw GeminiLiveError.server("closed (\(socket.closeCode.rawValue))")
            }
            throw GeminiLiveError.connection(error.localizedDescription)
        }

        let data: Data
        switch message {
        case let .data(value):
            data = value
        case let .string(value):
            data = Data(value.utf8)
        @unknown default:
            throw GeminiLiveError.connection("Unsupported message")
        }

        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GeminiLiveError.connection("Malformed message")
        }
        return object
    }

    private static func pcmRMS(_ data: Data) -> Double {
        let count = data.count / 2
        guard count > 0 else { return 0 }
        var sumSq: Double = 0
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let s = Double(Int16(littleEndian: samples[i])) / 32_768.0
                sumSq += s * s
            }
        }
        return sqrt(sumSq / Double(count))
    }

    private static func sampleRate(from mimeType: String) -> Double {
        for segment in mimeType.split(separator: ";") {
            let trimmed = segment.trimmingCharacters(in: .whitespaces).lowercased()
            if trimmed.hasPrefix("rate="),
               let value = Double(trimmed.dropFirst(5)),
               value > 0 {
                return value
            }
        }
        return 24_000
    }
}
