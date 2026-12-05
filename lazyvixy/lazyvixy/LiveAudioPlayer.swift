//
//  LiveAudioPlayer.swift
//  lazyvixy
//

import AVFoundation
import CoreMedia
import Foundation

/// Full-duplex audio I/O for Gemini Live:
/// - Speaker playback via `AVAudioEngine` + `AVAudioPlayerNode` (24 kHz PCM).
/// - Microphone capture via `AVCaptureSession` + `AVCaptureAudioDataOutput`
///   configured directly for 16 kHz 16-bit mono PCM so it works reliably on
///   every macOS mic (48 kHz built-in, AirPods, USB) without AVAudioEngine
///   graph-pull stalls.
@MainActor
final class LiveAudioPlayer {
    var onMicAudio: (Data) -> Void = { _ in }
    var onSpeakingChanged: (Bool) -> Void = { _ in }

    private var playbackEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var micCapture: MicSessionCapture?

    private var isPlaybackStarted = false
    private var playbackID = 0
    private var pendingBuffers = 0
    private var modelTurnActive = false
    private var trailingByte: UInt8?
    private var speakTailTask: Task<Void, Never>?

    func start(enableMic: Bool, startMicMuted: Bool = false) throws {
        stop()
        try startPlayback()
        if enableMic {
            let capture = MicSessionCapture { [weak self] chunk in
                Task { @MainActor [weak self] in
                    self?.onMicAudio(chunk)
                }
            }
            if startMicMuted {
                capture.setSpeaking(true)
            }
            capture.start()
            micCapture = capture
        }
    }

    func setMicMuted(_ muted: Bool) {
        micCapture?.setSpeaking(muted)
    }

    private func startPlayback() throws {
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        )!

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 1.0
        node.volume = 1.0
        engine.prepare()
        try engine.start()

        playbackEngine = engine
        playerNode = node
        isPlaybackStarted = true
        AILogger.log("playbackEngine started")
    }

    func enqueue(pcm16Data rawData: Data, sampleRate: Double = 24_000) {
        guard isPlaybackStarted, let engine = playbackEngine, let node = playerNode else {
            return
        }

        var bytes = Data()
        if let leftover = trailingByte {
            bytes.append(leftover)
            trailingByte = nil
        }
        bytes.append(rawData)

        if bytes.count % 2 != 0 {
            trailingByte = bytes.removeLast()
        }

        let frameCount = bytes.count / 2
        guard frameCount > 0 else { return }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(frameCount)
              ),
              let channel = buffer.floatChannelData?[0] else {
            return
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        bytes.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<frameCount {
                let sample = Int16(littleEndian: samples[i])
                channel[i] = Float(sample) / 32_768.0
            }
        }

        if !engine.isRunning {
            try? engine.start()
        }
        if !node.isPlaying {
            node.play()
        }

        speakTailTask?.cancel()
        speakTailTask = nil

        let wasSpeaking = pendingBuffers > 0 || modelTurnActive
        let token = playbackID
        modelTurnActive = true
        pendingBuffers += 1
        if !wasSpeaking {
            micCapture?.setSpeaking(true)
            onSpeakingChanged(true)
        }

        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.bufferPlayed(token: token)
            }
        }
    }

    /// Called when Gemini signals `turnComplete` for its current spoken reply.
    func markTurnComplete() {
        modelTurnActive = false
        maybeFinishSpeaking()
    }

    /// Immediately cuts off Gemini's voice.
    func interruptPlayback() {
        playbackID &+= 1
        speakTailTask?.cancel()
        speakTailTask = nil
        let wasSpeaking = pendingBuffers > 0 || modelTurnActive
        pendingBuffers = 0
        modelTurnActive = false
        trailingByte = nil
        if let node = playerNode {
            node.stop()
            node.reset()
        }
        micCapture?.setSpeaking(false)
        if wasSpeaking {
            onSpeakingChanged(false)
        }
    }

    func stop() {
        playbackID &+= 1
        speakTailTask?.cancel()
        speakTailTask = nil
        let wasSpeaking = pendingBuffers > 0 || modelTurnActive
        pendingBuffers = 0
        modelTurnActive = false
        trailingByte = nil

        micCapture?.stop()
        micCapture = nil

        if let node = playerNode {
            node.stop()
            playerNode = nil
        }
        if let playback = playbackEngine {
            playback.stop()
            playbackEngine = nil
        }
        isPlaybackStarted = false

        if wasSpeaking {
            onSpeakingChanged(false)
        }
    }

    private func bufferPlayed(token: Int) {
        guard token == playbackID else { return }
        pendingBuffers = max(0, pendingBuffers - 1)
        maybeFinishSpeaking()
    }

    private func maybeFinishSpeaking() {
        guard !modelTurnActive, pendingBuffers == 0 else { return }
        // Wait 450 ms after the final buffer drains to cover Bluetooth/speaker
        // playback latency so Gemini never hears the tail of its own voice.
        speakTailTask?.cancel()
        speakTailTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !self.modelTurnActive, self.pendingBuffers == 0 else { return }
            self.micCapture?.setSpeaking(false)
            self.onSpeakingChanged(false)
        }
    }
}

/// Captures microphone audio via `AVCaptureSession` as 16 kHz 16-bit mono PCM.
private final class MicSessionCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "lazyvixy.mic", qos: .userInteractive)
    private let lock = NSLock()
    private let onChunk: @Sendable (Data) -> Void

    private var isSpeaking = false
    private var accumulator = Data()
    private var callbackCount = 0
    // 100 ms of 16 kHz mono Int16 PCM = 3,200 bytes.
    private let chunkBytes = 3_200

    init(onChunk: @escaping @Sendable (Data) -> Void) {
        self.onChunk = onChunk
        super.init()
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            guard let device = AVCaptureDevice.default(for: .audio) else {
                AILogger.log("mic capture: no default audio device")
                return
            }
            AILogger.log("mic capture device=\(device.localizedName)")

            do {
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureAudioDataOutput()
                output.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 16_000,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
                output.setSampleBufferDelegate(self, queue: self.queue)

                self.session.beginConfiguration()
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                }
                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                }
                self.session.commitConfiguration()
                self.session.startRunning()
                AILogger.log("mic capture AVCaptureSession running=\(self.session.isRunning)")
            } catch {
                AILogger.log("mic capture setup error: \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        lock.lock()
        isSpeaking = false
        accumulator.removeAll(keepingCapacity: false)
        lock.unlock()

        let session = self.session
        queue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    func setSpeaking(_ speaking: Bool) {
        lock.lock()
        isSpeaking = speaking
        if speaking {
            accumulator.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return }

        var rawPCM = Data(count: length)
        let status = rawPCM.withUnsafeMutableBytes { dest -> OSStatus in
            guard let base = dest.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: length,
                destination: base
            )
        }
        guard status == kCMBlockBufferNoErr else { return }

        var chunkToSend: Data?
        lock.lock()
        callbackCount += 1
        if callbackCount == 1 {
            AILogger.log("first mic sampleBuffer bytes=\(length)")
        }
        if !isSpeaking {
            accumulator.append(rawPCM)
            if accumulator.count >= chunkBytes {
                chunkToSend = accumulator
                accumulator = Data()
            }
        }
        lock.unlock()

        if let chunkToSend {
            onChunk(chunkToSend)
        }
    }
}
