//
//  GestureEngine.swift
//  lazyvixy
//

@preconcurrency import AVFoundation
import AppKit
import Vision

@MainActor
final class GestureEngine: NSObject {
    var onStatus: (String) -> Void = { _ in }
    var onGesture: (String?) -> Void = { _ in }
    var onTrigger: (String) -> Void = { _ in }
    var onRefreshContext: () -> Void = {}
    var onCameraActive: (Bool) -> Void = { _ in }
    var onCalibrationEvent: (CalibrationEvent) -> Void = { _ in }
    var onInputPermission: (Bool) -> Void = { _ in }
    var onPaused: (Bool) -> Void = { _ in }
    var onPointerMode: (Bool) -> Void = { _ in }
    var onAskAIMode: (Bool) -> Void = { _ in }
    var onAskAIPointer: (CGPoint) -> Void = { _ in }

    private let session = AVCaptureSession()
    private let cameraQueue = DispatchQueue(
        label: "lazyvixy.camera",
        qos: .userInitiated
    )
    private var isConfigured = false
    private var isRunning = false
    private var lastProcessedAt = Date.distantPast

    private var pinchThreshold: CGFloat = 0.65
    private var scrollDeadzone: CGFloat = 0.06
    private var scrollRange: CGFloat = 0.35

    private var candidate: String?
    private var candidateSince = Date.distantPast
    private var candidateFired = false
    private var fiveActive = false

    private var scrollCenter: CGFloat?
    private var scrollHold = Date.distantPast
    private var lastScrollAt = Date.distantPast
    private var scrollAccumulator = 0.0

    private var calibrationStage: CalibrationStage?
    private var calibrationStageStart = Date.distantPast
    private var calibrationLastFrameAt = Date.distantPast
    private var calibrationSampledAt = Date.distantPast
    private var calibrationOpenSamples: [(ratio: CGFloat, size: CGFloat)] = []
    private var calibrationPinchSamples: [CGFloat] = []
    private var calibrationOpenRatio: CGFloat?
    private var calibrationPinchRatio: CGFloat?
    private var calibrationHandSize: CGFloat = 0
    private var calibrationScrollStartY: CGFloat?
    private var calibrationScrollTravel: CGFloat = 0

    private var inputTrusted = false
    private var lastTrustCheck = Date.distantPast
    private let pacer = FramePacer(interval: 1.0 / 20)
    private var pacerMode: PacerMode = .active
    private var videoDevice: AVCaptureDevice?

    // Pause toggle: showing open palm ("5") with both hands pauses or resumes
    // all gesture detection while keeping the camera idling at low FPS.
    private(set) var isPaused = false
    private var bothFiveSince: Date?
    private var pauseToggleArmed = true
    private var lastPauseToggleAt = Date.distantPast

    // Pointer mode: two hands showing peace ("2") toggles it on and off.
    // While on, one hand's index drives the cursor (smoothed with a One Euro
    // filter) and an off-hand thumb+index pinch clicks.
    private(set) var isPointerMode = false
    private var bothPeaceSince: Date?
    private var pointerToggleArmed = true
    private var lastPointerToggleAt = Date.distantPast
    private var pointerPosition: CGPoint?
    private var pointerHandAnchor: CGPoint?
    private var pointerFilter = OneEuroFilter2D(minCutoff: 1.15, beta: 4.5, dCutoff: 1.0)
    private var clickArmed = false
    private var pinchSince: Date?
    private var unpinchedSince: Date?
    private var triggerLastSeenAt = Date.distantPast
    private var lastClickAt = Date.distantPast
    private var lastClickPoint: CGPoint?
    private var pointerLastSeenAt = Date.distantPast

    // Ask AI mode: showing "1" (index finger) on both hands toggles a
    // persistent Gemini Live voice + screen assistant.
    private(set) var isAskAIMode = false
    private var bothIndexSince: Date?
    private var askAIToggleArmed = true
    private var lastAskAIToggleAt = Date.distantPast

    override init() {
        super.init()
        if let calibration = GestureCalibrationStore.load() {
            apply(calibration)
        }
    }

    func start() {
        refreshInputPermission(prompt: false)
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            onStatus("Requesting camera access")
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if granted {
                        self.configureAndStart()
                    } else {
                        self.onCameraActive(false)
                        self.onStatus("Camera access is required for gestures")
                    }
                }
            }
        default:
            onCameraActive(false)
            onStatus("Allow camera access in Privacy & Security settings")
        }
    }

    func stop() {
        cancelCalibrationIfNeeded()
        guard isRunning else { return }
        isRunning = false
        let session = self.session
        cameraQueue.async {
            session.stopRunning()
        }
    }

    /// Starts the guided flow: open palm, pinch, then comfortable scroll range.
    func startCalibration() {
        guard calibrationStage == nil else { return }

        resetCalibration()
        candidate = nil
        candidateFired = false
        fiveActive = false
        resetScroll()

        calibrationStage = .open
        calibrationStageStart = Date()
        onGesture(nil)
        onCalibrationEvent(.started)
        announce(.open)
    }

    func cancelCalibration() {
        guard calibrationStage != nil else { return }
        resetCalibration()
        candidate = nil
        candidateFired = false
        fiveActive = false
        resetScroll()
        onGesture(nil)
        onCalibrationEvent(.cancelled)
        onStatus("Calibration cancelled")
    }

    private func configureAndStart() {
        guard !isConfigured else {
            startSession()
            return
        }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .vga640x480

        guard let camera = AVCaptureDevice.default(
            .builtInWideAngleCamera,
            for: .video,
            position: .front
        ) ?? AVCaptureDevice.default(for: .video) else {
            onStatus("No camera is available")
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: camera)
            guard session.canAddInput(input) else {
                onStatus("Could not connect to the camera")
                return
            }
            session.addInput(input)
            videoDevice = camera

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ]
            output.setSampleBufferDelegate(self, queue: cameraQueue)
            guard session.canAddOutput(output) else {
                onStatus("Could not read camera frames")
                return
            }
            session.addOutput(output)

            if let connection = output.connection(with: .video),
               connection.isVideoMirroringSupported {
                connection.isVideoMirrored = true
            }
            isConfigured = true
            startSession()
        } catch {
            onStatus("Camera error: \(error.localizedDescription)")
        }
    }

    private func startSession() {
        guard !isRunning else { return }
        isRunning = true
        let session = self.session
        cameraQueue.async {
            session.startRunning()
            Task { @MainActor [weak self] in
                self?.onCameraActive(true)
                self?.onStatus("Show a hand to begin")
            }
        }
    }

    private func process(
        _ request: VNDetectHumanHandPoseRequest,
        at now: Date
    ) {
        guard isRunning, now >= lastProcessedAt else { return }
        lastProcessedAt = now

        if now.timeIntervalSince(lastTrustCheck) > 1.5 {
            refreshInputPermission(prompt: false)
        }

        let hands = (request.results ?? []).compactMap(HandLandmarks.init)
        updatePacer(handsEmpty: hands.isEmpty)

        if calibrationStage != nil {
            processCalibration(hands, at: now)
            return
        }

        if handlePauseToggle(hands, at: now) {
            return
        }

        if isPaused {
            return
        }

        if handlePointerToggle(hands, at: now) {
            return
        }

        if isPointerMode {
            processPointer(hands, at: now)
            return
        }

        if handleAskAIToggle(hands, at: now) {
            return
        }

        if isAskAIMode {
            processAskAI(hands, at: now)
            return
        }

        if hands.count == 1 {
            processOneHand(hands[0], at: now)
        } else {
            processTwoOrNoHands(hands, at: now)
        }
    }

    private func processOneHand(_ hand: HandLandmarks, at now: Date) {
        let peace = hand.isPeace
        let five = hand.isFive
        if five && !fiveActive {
            onRefreshContext()
        }
        fiveActive = five

        let point = peace || five ? nil : hand.pointingDirection
        updateCandidate(point, at: now)
        onGesture(point ?? (five ? "five" : (peace ? "peace" : nil)))

        if peace {
            processPeaceScroll(hand, at: now)
        } else {
            resetScroll()
            if let point {
                onStatus(point.replacingOccurrences(of: "_", with: " ").capitalized)
            } else if five {
                onStatus("Refreshing gesture context")
            } else {
                onStatus("Show a supported gesture")
            }
        }
    }

    private func processPeaceScroll(_ hand: HandLandmarks, at now: Date) {
        let handY = hand[9].y
        if scrollCenter == nil {
            scrollCenter = handY
            scrollHold = now
            scrollAccumulator = 0
            lastScrollAt = now
            onStatus("Peace · scroll ready")
        } else if now.timeIntervalSince(scrollHold) < GestureTiming.scrollArm {
            scrollCenter = handY
            lastScrollAt = now
            onStatus("Peace · scroll ready")
        } else if let scrollCenter {
            let dt = min(max(now.timeIntervalSince(lastScrollAt), 0.001), 0.25)
            lastScrollAt = now
            let offset = handY - scrollCenter
            let steps = updateRateScroll(offset: offset, dt: dt)
            if steps != 0 {
                postScroll(steps)
            }
            if abs(offset) <= scrollDeadzone {
                onStatus("Peace · move up or down")
            } else {
                onStatus(offset > 0 ? "Scroll up" : "Scroll down")
            }
        }
    }

    private func processTwoOrNoHands(_ hands: [HandLandmarks], at now: Date) {
        fiveActive = false
        resetScroll()

        let gesture = hands.count == 2 ? twoHandGesture(hands) : nil
        updateCandidate(gesture, at: now)
        onGesture(gesture)

        if let gesture {
            onStatus(gesture.replacingOccurrences(of: "_", with: " ").capitalized)
        } else {
            onStatus(hands.isEmpty ? "No hand" : "Two hands detected")
        }
    }

    // MARK: - Pause / resume

    /// Both open palms ("5" on both hands) toggles detection pause/resume.
    /// Latched so holding both palms up does not flip repeatedly.
    private func handlePauseToggle(
        _ hands: [HandLandmarks],
        at now: Date
    ) -> Bool {
        let bothFive = hands.count == 2 && hands.allSatisfy(\.isFive)

        guard bothFive else {
            bothFiveSince = nil
            if now.timeIntervalSince(lastPauseToggleAt) > 0.7 {
                pauseToggleArmed = true
            }
            return false
        }

        if bothFiveSince == nil {
            bothFiveSince = now
        }

        if pauseToggleArmed,
           let since = bothFiveSince,
           now.timeIntervalSince(since) >= 0.30 {
            pauseToggleArmed = false
            lastPauseToggleAt = now
            setPaused(!isPaused)
        }

        candidate = nil
        candidateFired = false
        onGesture(isPaused ? "pause_toggle" : nil)
        onStatus(isPaused
            ? "Paused · two-hand 5 to resume"
            : "Detection resumed")
        return true
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        if paused {
            if isAskAIMode { setAskAIMode(false) }
            if isPointerMode { setPointerMode(false) }
        }
        isPaused = paused
        bothFiveSince = paused ? Date() : nil
        candidate = nil
        candidateFired = false
        resetScroll()
        fiveActive = false
        updatePacer(handsEmpty: paused)
        onPaused(paused)
        onGesture(paused ? "pause_toggle" : nil)
        onStatus(paused
            ? "Paused · two-hand 5 to resume"
            : "Detection resumed")
    }

    // MARK: - Pointer mode

    /// Two hands showing peace ("2") toggle pointer mode on and off.
    /// Latched so holding it does not flip repeatedly, and completely distinct
    /// from pointing + off-hand pinching.
    private func handlePointerToggle(
        _ hands: [HandLandmarks],
        at now: Date
    ) -> Bool {
        let bothPeace = hands.count == 2 && hands.allSatisfy(\.isPeace)

        guard bothPeace else {
            bothPeaceSince = nil
            if now.timeIntervalSince(lastPointerToggleAt) > 0.6 {
                pointerToggleArmed = true
            }
            return false
        }

        if bothPeaceSince == nil {
            bothPeaceSince = now
        }

        if pointerToggleArmed,
           let since = bothPeaceSince,
           now.timeIntervalSince(since) >= GestureTiming.pointerHold {
            pointerToggleArmed = false
            lastPointerToggleAt = now
            setPointerMode(!isPointerMode)
        }

        candidate = nil
        candidateFired = false
        onGesture(isPointerMode ? "pointer_toggle" : nil)
        onStatus(isPointerMode
            ? "Pointer on · point to move · other hand pinches"
            : "Pointer mode off")
        return true
    }

    private func setPointerMode(_ on: Bool) {
        guard isPointerMode != on else { return }
        if on, isAskAIMode {
            setAskAIMode(false)
        }
        isPointerMode = on
        bothPeaceSince = on ? Date() : nil
        resetPointerTracking()
        resetPointerClickState()
        candidate = nil
        candidateFired = false
        resetScroll()
        fiveActive = false
        onPointerMode(on)
        onGesture(on ? "pointer_toggle" : nil)
    }

    // MARK: - Ask AI mode

    /// Showing "1" (index finger) on both hands toggles live AI mode.
    /// Latched like pointer mode so holding it does not flip repeatedly.
    private func handleAskAIToggle(
        _ hands: [HandLandmarks],
        at now: Date
    ) -> Bool {
        let bothIndex = hands.count == 2 && hands.allSatisfy(\.isIndexOnly)

        guard bothIndex else {
            bothIndexSince = nil
            if now.timeIntervalSince(lastAskAIToggleAt) > 0.6 {
                askAIToggleArmed = true
            }
            return false
        }

        if bothIndexSince == nil {
            bothIndexSince = now
        }

        if askAIToggleArmed,
           let since = bothIndexSince,
           now.timeIntervalSince(since) >= GestureTiming.pointerHold {
            askAIToggleArmed = false
            lastAskAIToggleAt = now
            setAskAIMode(!isAskAIMode)
        }

        candidate = nil
        candidateFired = false
        onGesture(isAskAIMode ? "ask_ai" : nil)
        onStatus(isAskAIMode
            ? "AI live · point or speak"
            : "AI mode off")
        return true
    }

    func setAskAIMode(_ on: Bool) {
        guard isAskAIMode != on else { return }
        if on, isPointerMode {
            setPointerMode(false)
        }

        isAskAIMode = on
        bothIndexSince = on ? Date() : nil
        candidate = nil
        candidateFired = false
        resetScroll()
        fiveActive = false
        if on {
            resetPointerTracking()
            onStatus("AI live · point at anything & talk")
        } else {
            resetPointerTracking()
            onStatus("AI mode off")
        }
        onAskAIMode(on)
        onGesture(on ? "ask_ai" : nil)
    }

    private func processAskAI(_ hands: [HandLandmarks], at now: Date) {
        // Pointing with one hand moves the cursor so the live assistant sees
        // where you are pointing. Normal gestures stay muted while live.
        if let hand = selectPointerHand(from: hands, at: now) {
            updatePointer(with: hand, at: now)
            if let point = pointerPosition {
                onAskAIPointer(point)
            }
            onStatus("AI live · pointing & listening")
        } else {
            onStatus("AI live · point or speak · two-hand 1 to stop")
        }
    }

    private enum PacerMode {
        case idle
        case active
        case pointer
    }

    private func updatePacer(handsEmpty: Bool) {
        let next: PacerMode
        if handsEmpty || isPaused {
            next = .idle
        } else if isPointerMode || isAskAIMode {
            next = .pointer
        } else {
            next = .active
        }
        guard next != pacerMode else { return }
        pacerMode = next
        switch next {
        case .idle:
            pacer.setInterval(0.1) // 10 fps
            setCameraFrameRate(15)
        case .active:
            pacer.setInterval(0.05) // 20 fps
            setCameraFrameRate(30)
        case .pointer:
            pacer.setInterval(1.0 / 30.0) // 30 fps for low-latency cursor tracking
            setCameraFrameRate(30)
        }
    }

    /// Slows the camera itself while idle; the capture pipeline is a large
    /// part of the background cost.
    private func setCameraFrameRate(_ fps: Double) {
        guard let device = videoDevice else { return }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        guard device.activeVideoMinFrameDuration != duration else { return }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
        } catch {
            // Not all formats support the request; keep the current rate.
        }
    }

    private func processPointer(_ hands: [HandLandmarks], at now: Date) {
        // Single-hand peace sign scrolls right inside cursor mode without
        // moving the cursor (two-hand peace still toggles cursor mode off).
        if hands.count == 1, hands[0].isPeace {
            pinchSince = nil
            unpinchedSince = nil
            clickArmed = false
            processPeaceScroll(hands[0], at: now)
            return
        }
        resetScroll()

        // Identify the pointing hand first so the pointing hand can never
        // trigger clicks on itself.
        let pointerIndex = selectPointerHandIndex(from: hands, at: now)

        // The trigger hand must be a separate second hand.
        let triggerHand: HandLandmarks? = {
            guard hands.count >= 2, let pointerIndex else { return nil }
            return hands.enumerated()
                .first(where: { $0.offset != pointerIndex })?
                .element
        }()

        var freezeCursorForClick = false

        let pinchOn = min(max(pinchThreshold * 0.72, 0.38), 0.50)
        let pinchOff = pinchOn + 0.14
        let pinchFreeze = pinchOn + 0.08

        if let trigger = triggerHand, trigger.pinchConfidence >= 0.22 {
            triggerLastSeenAt = now
            let ratio = trigger.pinchRatio

            if ratio <= pinchFreeze {
                // Lock the cursor steady right before contact so clicks land
                // cleanly on small targets.
                freezeCursorForClick = true
            }

            if ratio <= pinchOn {
                unpinchedSince = nil
                if pinchSince == nil {
                    pinchSince = now
                }
                if clickArmed,
                   let since = pinchSince,
                   now.timeIntervalSince(since) >= 0.07,
                   now.timeIntervalSince(lastClickAt) >= 0.28 {
                    clickArmed = false
                    clickAtPointer(at: now)
                    onStatus("Pointer · click")
                }
            } else if ratio >= pinchOff {
                pinchSince = nil
                if unpinchedSince == nil {
                    unpinchedSince = now
                }
                if now.timeIntervalSince(unpinchedSince ?? now) >= 0.04 {
                    clickArmed = true
                }
            }
            // Inside the hysteresis deadband between pinchOn and pinchOff:
            // hold current state without firing or re-arming.
        } else if now.timeIntervalSince(triggerLastSeenAt) > 0.30 {
            // Only disarm once the off-hand is actually gone (never on a
            // single occluded frame right as fingers touch).
            pinchSince = nil
            unpinchedSince = nil
            clickArmed = false
        }

        guard let pointerIndex else {
            onStatus("Pointer · point with one hand · pinch with other")
            return
        }

        if !freezeCursorForClick {
            updatePointer(with: hands[pointerIndex], at: now)
        } else {
            pointerLastSeenAt = now
        }

        if triggerHand == nil {
            onStatus("Pointer · pinch with other hand to click")
        } else if clickArmed {
            onStatus("Pointer · ready · pinch to click")
        }
    }

    private func resetPointerTracking() {
        pointerPosition = nil
        pointerHandAnchor = nil
        pointerLastSeenAt = .distantPast
        pointerFilter.reset()
    }

    private func resetPointerClickState() {
        clickArmed = false
        pinchSince = nil
        unpinchedSince = nil
        triggerLastSeenAt = .distantPast
        lastClickAt = .distantPast
        lastClickPoint = nil
    }

    private func selectPointerHand(
        from hands: [HandLandmarks],
        at now: Date
    ) -> HandLandmarks? {
        guard let index = selectPointerHandIndex(from: hands, at: now) else {
            return nil
        }
        return hands[index]
    }

    /// Locks onto the active pointer hand by nearest position with pose
    /// hysteresis so brief finger twitches don't stutter and the off-hand
    /// never steals the cursor.
    private func selectPointerHandIndex(
        from hands: [HandLandmarks],
        at now: Date
    ) -> Int? {
        let elapsed = now.timeIntervalSince(pointerLastSeenAt)
        if elapsed > 0.35 {
            pointerHandAnchor = nil
            pointerFilter.reset()
        }

        if let anchor = pointerHandAnchor {
            // Sticky match: any non-fist/peace/five hand with index extended
            // near the previous anchor keeps tracking smoothly.
            let stickyCandidates = hands.enumerated().filter { _, hand in
                hand.isIndexExtended
                    && !hand.isFist
                    && !hand.isPeace
                    && !hand.isThree
                    && !hand.isFive
            }
            if let nearest = stickyCandidates.min(by: {
                hypot($0.element.pointerAnchor.x - anchor.x, $0.element.pointerAnchor.y - anchor.y)
                    < hypot($1.element.pointerAnchor.x - anchor.x, $1.element.pointerAnchor.y - anchor.y)
            }) {
                let dist = hypot(
                    nearest.element.pointerAnchor.x - anchor.x,
                    nearest.element.pointerAnchor.y - anchor.y
                )
                if dist <= 0.28 {
                    return nearest.offset
                }
            }
            // Brief grace window before switching to a different hand prevents
            // 1-frame teleports.
            if elapsed < 0.15 {
                return nil
            }
        }

        let fresh = hands.enumerated().filter { $0.element.isIndexOnly }
        return fresh.max(by: { $0.element.size < $1.element.size })?.offset
    }

    private func updatePointer(with hand: HandLandmarks, at now: Date) {
        guard hand.pointerConfidence >= 0.45 else { return }

        let anchor = hand.pointerAnchor
        // Reject impossible single-frame landmark glitches while locked.
        if let prevAnchor = pointerHandAnchor,
           now.timeIntervalSince(pointerLastSeenAt) < 0.12,
           hypot(anchor.x - prevAnchor.x, anchor.y - prevAnchor.y) > 0.35 {
            return
        }

        pointerHandAnchor = anchor
        pointerLastSeenAt = now

        let filtered = pointerFilter.filter(anchor, at: now)
        let target = screenPoint(for: filtered)

        // Micro-deadzone: hold dead still under 2 pt so tiny hand tremors
        // don't shiver over small buttons.
        if let current = pointerPosition,
           hypot(target.x - current.x, target.y - current.y) < 2.0 {
            return
        }

        pointerPosition = target
        postPointerMove(to: target)
    }

    private func clickAtPointer(at now: Date) {
        guard inputTrusted, let current = pointerPosition else { return }

        // Double-click snapping: a second click within 0.60s and 25 pt snaps
        // to the exact first click point with clickState = 2 so opening
        // folders and selecting words feels effortless.
        let isDoubleClick: Bool
        let targetPoint: CGPoint
        if let prev = lastClickPoint,
           now.timeIntervalSince(lastClickAt) <= 0.60,
           hypot(current.x - prev.x, current.y - prev.y) <= 25 {
            isDoubleClick = true
            targetPoint = prev
        } else {
            isDoubleClick = false
            targetPoint = current
        }

        lastClickAt = now
        lastClickPoint = isDoubleClick ? nil : targetPoint

        let source = CGEventSource(stateID: .hidSystemState)
        let clickState: Int64 = isDoubleClick ? 2 : 1

        let down = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseDown,
            mouseCursorPosition: targetPoint,
            mouseButton: .left
        )
        down?.setIntegerValueField(.mouseEventClickState, value: clickState)
        down?.post(tap: .cghidEventTap)

        let up = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: targetPoint,
            mouseButton: .left
        )
        up?.setIntegerValueField(.mouseEventClickState, value: clickState)
        up?.post(tap: .cghidEventTap)
    }

    private func postPointerMove(to point: CGPoint) {
        guard inputTrusted else { return }
        CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        )?.post(tap: .cghidEventTap)
    }

    /// Maps a normalized hand anchor in camera space (0…1, origin top-left)
    /// onto the main screen using an ergonomic asymmetric active zone so
    /// reaching the Dock or corners never pushes your wrist out of frame.
    private func screenPoint(for anchor: CGPoint) -> CGPoint {
        let screen = NSScreen.screens.first ?? NSScreen.main
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1470, height: 956)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.height

        let leftInset: CGFloat = 0.17
        let rightInset: CGFloat = 0.17
        let topInset: CGFloat = 0.12
        let bottomInset: CGFloat = 0.34

        let nx = min(max((anchor.x - leftInset) / (1 - leftInset - rightInset), 0), 1)
        let ny = min(max((anchor.y - topInset) / (1 - topInset - bottomInset), 0), 1)

        // Cocoa frames use a bottom-left origin; CGEvent uses top-left.
        let cocoaY = frame.maxY - ny * frame.height
        return CGPoint(
            x: frame.minX + nx * frame.width,
            y: primaryHeight - cocoaY
        )
    }

    // MARK: - Calibration

    private func processCalibration(_ hands: [HandLandmarks], at now: Date) {
        guard let stage = calibrationStage else { return }

        // Do not count time while the camera is stalled, for example while it
        // is still starting up or the display was asleep.
        if now.timeIntervalSince(calibrationLastFrameAt) > 0.5 {
            calibrationStageStart = now
            calibrationScrollStartY = nil
        }
        calibrationLastFrameAt = now

        guard hands.count == 1 else {
            calibrationStageStart = now
            calibrationScrollStartY = nil
            if stage == .pinch {
                calibrationPinchSamples.removeAll()
            }
            onGesture(nil)
            onCalibrationEvent(.progress(0))
            onStatus(stage == .scroll
                ? "Calibrate · use one hand"
                : "Calibrate · show one hand")
            return
        }

        let hand = hands[0]
        onGesture(displayGesture(for: hand))

        switch stage {
        case .open:
            guard hand.isOpenPalm else {
                calibrationStageStart = now
                calibrationOpenSamples.removeAll()
                onCalibrationEvent(.progress(0))
                onStatus("Calibrate · open your palm")
                return
            }

            calibrationOpenSamples.append((hand.pinchRatio, hand.size))
            let elapsed = now.timeIntervalSince(calibrationStageStart)
            let progress = min(elapsed / CalibrationTiming.openHold, 1)
            emitCalibrationProgress(progress, at: now)
            onStatus("Calibrate · hold your palm open")

            if progress >= 1 {
                let ratios = calibrationOpenSamples.map(\.ratio)
                let sizes = calibrationOpenSamples.map(\.size)
                calibrationOpenRatio = average(ratios)
                calibrationHandSize = average(sizes)
                beginStage(.pinch, at: now)
            }

        case .pinch:
            let openRatio = calibrationOpenRatio ?? 1
            let target = min(0.6, max(0.2, openRatio * 0.7))
            guard hand.pinchRatio < target else {
                calibrationStageStart = now
                calibrationPinchSamples.removeAll()
                onCalibrationEvent(.progress(0))
                onStatus("Calibrate · pinch thumb and index")
                return
            }

            calibrationPinchSamples.append(hand.pinchRatio)
            let elapsed = now.timeIntervalSince(calibrationStageStart)
            let progress = min(elapsed / CalibrationTiming.pinchHold, 1)
            emitCalibrationProgress(progress, at: now)
            onStatus("Calibrate · hold the pinch")

            if progress >= 1 {
                calibrationPinchRatio = average(calibrationPinchSamples)
                beginStage(.scroll, at: now)
            }

        case .scroll:
            guard hand.isPeace else {
                calibrationStageStart = now
                calibrationScrollStartY = nil
                onCalibrationEvent(.progress(0))
                onStatus("Calibrate · hold a peace sign")
                return
            }

            let elapsed = now.timeIntervalSince(calibrationStageStart)
            if elapsed < CalibrationTiming.scrollArm {
                onCalibrationEvent(.progress(0))
                onStatus("Calibrate · hold still")
                return
            }

            if calibrationScrollStartY == nil {
                calibrationScrollStartY = hand[9].y
            }
            if let start = calibrationScrollStartY {
                calibrationScrollTravel = max(
                    calibrationScrollTravel,
                    abs(hand[9].y - start)
                )
            }

            let measuring = elapsed - CalibrationTiming.scrollArm
            let progress = min(measuring / CalibrationTiming.scrollHold, 1)
            emitCalibrationProgress(progress, at: now)
            onStatus("Calibrate · move up and down")

            if progress >= 1 {
                finishCalibration()
            }
        }
    }

    private func beginStage(_ stage: CalibrationStage, at now: Date) {
        calibrationStage = stage
        calibrationStageStart = now
        calibrationSampledAt = .distantPast
        calibrationPinchSamples.removeAll()
        calibrationScrollStartY = nil
        announce(stage)
    }

    private func announce(_ stage: CalibrationStage) {
        let index: Int
        let title: String
        let detail: String

        switch stage {
        case .open:
            index = 1
            title = "Open palm"
            detail = "Hold your hand open, fingers spread, facing the camera."
        case .pinch:
            index = 2
            title = "Pinch"
            detail = "Touch your thumb and index finger together and hold."
        case .scroll:
            index = 3
            title = "Scroll range"
            detail = "Make a peace sign, then move your hand up and down."
        }

        onCalibrationEvent(.step(index: index, title: title, detail: detail))
        onStatus("Calibrate · \(title.lowercased())")
    }

    private func finishCalibration() {
        let openRatio = calibrationOpenRatio ?? 1
        let pinchedRatio = calibrationPinchRatio ?? 0.3
        let midpoint = (openRatio + pinchedRatio) / 2
        let pinch = pinchedRatio < openRatio * 0.9
            ? min(max(midpoint, 0.2), 0.8)
            : 0.65

        let measuredRange = calibrationScrollTravel >= 0.08
            ? calibrationScrollTravel * 0.9
            : CGFloat(GestureCalibration.fallback.scrollRange)
        let range = min(max(CGFloat(measuredRange), 0.15), 0.6)
        let deadzone = min(max(range * 0.17, 0.03), 0.09)

        let calibration = GestureCalibration(
            pinchThreshold: Double(pinch),
            scrollDeadzone: Double(deadzone),
            scrollRange: Double(range),
            openPinchRatio: Double(openRatio),
            pinchedPinchRatio: Double(pinchedRatio),
            handSize: Double(calibrationHandSize),
            calibratedAt: Date()
        )

        apply(calibration)
        GestureCalibrationStore.save(calibration)
        resetCalibration()
        candidate = nil
        candidateFired = false
        fiveActive = false
        resetScroll()
        onGesture(nil)
        onCalibrationEvent(.finished(calibration))
        onStatus("Calibration saved")
    }

    private func apply(_ calibration: GestureCalibration) {
        pinchThreshold = CGFloat(calibration.pinchThreshold)
        scrollDeadzone = CGFloat(calibration.scrollDeadzone)
        scrollRange = CGFloat(calibration.scrollRange)
    }

    private func resetCalibration() {
        calibrationStage = nil
        calibrationStageStart = .distantPast
        calibrationLastFrameAt = .distantPast
        calibrationSampledAt = .distantPast
        calibrationOpenSamples.removeAll()
        calibrationPinchSamples.removeAll()
        calibrationOpenRatio = nil
        calibrationPinchRatio = nil
        calibrationHandSize = 0
        calibrationScrollStartY = nil
        calibrationScrollTravel = 0
    }

    private func cancelCalibrationIfNeeded() {
        guard calibrationStage != nil else { return }
        resetCalibration()
        onCalibrationEvent(.cancelled)
    }

    private func emitCalibrationProgress(_ value: Double, at now: Date) {
        guard now.timeIntervalSince(calibrationSampledAt) >= 0.08 else { return }
        calibrationSampledAt = now
        onCalibrationEvent(.progress(value))
    }

    private func displayGesture(for hand: HandLandmarks) -> String? {
        if hand.isPeace { return "peace" }
        if hand.isFive { return "five" }
        return hand.pointingDirection
    }

    private func average(_ values: [CGFloat]) -> CGFloat {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / CGFloat(values.count)
    }

    private func updateCandidate(_ gesture: String?, at now: Date) {
        guard let gesture else {
            candidate = nil
            candidateFired = false
            return
        }

        if gesture != candidate {
            candidate = gesture
            candidateSince = now
            candidateFired = false
        } else if !candidateFired,
                  now.timeIntervalSince(candidateSince) >= GestureTiming.gestureHold {
            candidateFired = true
            onTrigger(gesture)
        }
    }

    private func resetScroll() {
        scrollCenter = nil
        scrollAccumulator = 0
    }

    private func updateRateScroll(offset: CGFloat, dt: TimeInterval) -> Int {
        let direction = offset > 0 ? 1.0 : -1.0
        if scrollAccumulator * direction < 0 {
            scrollAccumulator = 0
        }

        let distance = abs(offset)
        guard distance > scrollDeadzone else { return 0 }
        let span = scrollRange - scrollDeadzone
        let amount = min((distance - scrollDeadzone) / span, 1)
        let speed = GestureTiming.scrollMin
            + amount * (GestureTiming.scrollMax - GestureTiming.scrollMin)
        scrollAccumulator += speed * dt * direction
        let steps = Int(scrollAccumulator)
        if steps != 0 {
            scrollAccumulator -= Double(steps)
        }
        return steps
    }

    private func postScroll(_ steps: Int) {
        guard inputTrusted else {
            if Date().timeIntervalSince(lastTrustCheck) > 1 {
                refreshInputPermission(prompt: false)
            }
            if !inputTrusted {
                onStatus("Allow Accessibility to scroll")
            }
            return
        }

        let clamped = max(-10, min(10, steps))
        CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: Int32(clamped),
            wheel2: 0,
            wheel3: 0
        )?.post(tap: .cghidEventTap)
    }

    /// Synthesized scroll events require Accessibility trust. Ad-hoc / rebuilt
    /// debug binaries may lose the grant, so re-check periodically.
    private func refreshInputPermission(prompt: Bool) {
        lastTrustCheck = Date()
        let trusted: Bool
        if !AXIsProcessTrusted() && prompt {
            let options = [
                kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true,
            ] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(options)
        } else {
            trusted = AXIsProcessTrusted()
        }
        guard trusted != inputTrusted else { return }
        inputTrusted = trusted
        onInputPermission(trusted)
        if !trusted {
            onStatus("Allow Accessibility to enable scrolling")
        }
    }

    private func twoHandGesture(_ hands: [HandLandmarks]) -> String? {
        let first = hands[0]
        let second = hands[1]
        let scale = (first.size + second.size) / 2
        guard scale > 0.000001 else { return nil }

        let separation = HandLandmarks.distance(first[8], second[8]) / scale
        let pinching = hands.allSatisfy { $0.pinchRatio < pinchThreshold }
        let palms = hands.allSatisfy { $0.extendedFingers.allSatisfy(\.value) }
        let fists = hands.allSatisfy { $0.isFist }

        if fists { return "two_fists" }
        if pinching {
            return separation <= 1.6 ? "pinch_together" : "pinch_apart"
        }
        if palms {
            return separation <= 1.6 ? "clap" : "two_palms"
        }
        return nil
    }
}

extension GestureEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    /// Throttles Vision to a fixed frame rate. The delegate is called serially
    /// on `cameraQueue`, so a small lock is enough here.
    private final class FramePacer: @unchecked Sendable {
        private let lock = NSLock()
        private var interval: TimeInterval
        private var last = Date.distantPast

        init(interval: TimeInterval) {
            self.interval = interval
        }

        func setInterval(_ value: TimeInterval) {
            lock.lock()
            interval = value
            lock.unlock()
        }

        func accept(_ now: Date) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard now.timeIntervalSince(last) >= interval else { return false }
            last = now
            return true
        }
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = Date()
        guard pacer.accept(now) else { return }

        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        let handler = VNImageRequestHandler(
            cmSampleBuffer: sampleBuffer,
            orientation: .up,
            options: [:]
        )
        do {
            try handler.perform([request])
            Task { @MainActor [weak self] in
                self?.process(request, at: now)
            }
        } catch {
            Task { @MainActor [weak self] in
                self?.onCameraActive(false)
                self?.onStatus("Hand tracking error: \(error.localizedDescription)")
            }
        }
    }
}

private enum GestureTiming {
    static let gestureHold = 0.18
    static let pointerHold = 0.25
    static let scrollArm = 0.2
    static let scrollMin = 8.0
    static let scrollMax = 30.0
}

private enum CalibrationTiming {
    static let openHold: TimeInterval = 1.0
    static let pinchHold: TimeInterval = 0.8
    static let scrollArm: TimeInterval = 0.4
    static let scrollHold: TimeInterval = 3.5
}

private enum CalibrationStage {
    case open
    case pinch
    case scroll
}

/// Speed-adaptive One Euro filter (Casiez et al., CHI 2012) for 2D pointer
/// coordinates: heavy damping at rest to kill hand tremor, high cutoff during
/// fast sweeps for low lag.
private struct OneEuroFilter2D {
    private var xFilter: OneEuroFilter1D
    private var yFilter: OneEuroFilter1D

    init(minCutoff: Double, beta: Double, dCutoff: Double) {
        xFilter = OneEuroFilter1D(minCutoff: minCutoff, beta: beta, dCutoff: dCutoff)
        yFilter = OneEuroFilter1D(minCutoff: minCutoff, beta: beta, dCutoff: dCutoff)
    }

    mutating func reset() {
        xFilter.reset()
        yFilter.reset()
    }

    mutating func filter(_ point: CGPoint, at timestamp: Date) -> CGPoint {
        CGPoint(
            x: xFilter.filter(Double(point.x), at: timestamp),
            y: yFilter.filter(Double(point.y), at: timestamp)
        )
    }
}

private struct OneEuroFilter1D {
    let minCutoff: Double
    let beta: Double
    let dCutoff: Double

    private var lastTimestamp: Date?
    private var xPrev: Double?
    private var dxPrev: Double = 0

    init(minCutoff: Double, beta: Double, dCutoff: Double) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.dCutoff = dCutoff
    }

    mutating func reset() {
        lastTimestamp = nil
        xPrev = nil
        dxPrev = 0
    }

    mutating func filter(_ value: Double, at timestamp: Date) -> Double {
        guard let lastTimestamp, let xPrev else {
            self.lastTimestamp = timestamp
            self.xPrev = value
            self.dxPrev = 0
            return value
        }

        let dt = max(timestamp.timeIntervalSince(lastTimestamp), 1.0 / 120.0)
        self.lastTimestamp = timestamp

        let rawDerivative = (value - xPrev) / dt
        let alphaD = Self.smoothingFactor(dt: dt, cutoff: dCutoff)
        let smoothedDerivative = alphaD * rawDerivative + (1 - alphaD) * dxPrev
        self.dxPrev = smoothedDerivative

        let cutoff = minCutoff + beta * abs(smoothedDerivative)
        let alpha = Self.smoothingFactor(dt: dt, cutoff: cutoff)
        let filtered = alpha * value + (1 - alpha) * xPrev
        self.xPrev = filtered
        return filtered
    }

    private static func smoothingFactor(dt: Double, cutoff: Double) -> Double {
        let tau = 1.0 / (2.0 * Double.pi * max(cutoff, 0.001))
        return 1.0 / (1.0 + tau / dt)
    }
}

private struct HandLandmarks {
    let points: [CGPoint]
    let confidences: [Float]

    init?(observation: VNHumanHandPoseObservation) {
        var points: [CGPoint] = []
        var confidences: [Float] = []
        points.reserveCapacity(21)
        confidences.reserveCapacity(21)
        for joint in Self.joints {
            guard let point = try? observation.recognizedPoint(joint),
                  point.confidence >= 0.2 else {
                return nil
            }
            points.append(CGPoint(
                x: point.location.x,
                y: 1 - point.location.y
            ))
            confidences.append(point.confidence)
        }
        self.points = points
        self.confidences = confidences
    }

    subscript(index: Int) -> CGPoint {
        points[index]
    }

    /// Blend of index knuckle (70%) and index tip (30%) — dramatically less
    /// jitter than tracking the raw fingertip alone while keeping natural aim.
    var pointerAnchor: CGPoint {
        let mcp = points[5]
        let tip = points[8]
        return CGPoint(
            x: mcp.x * 0.7 + tip.x * 0.3,
            y: mcp.y * 0.7 + tip.y * 0.3
        )
    }

    var pointerConfidence: Float {
        min(confidences[5], confidences[8])
    }

    var extendedFingers: [Finger: Bool] {
        [
            .index: isExtended(pip: 6, tip: 8),
            .middle: isExtended(pip: 10, tip: 12),
            .ring: isExtended(pip: 14, tip: 16),
            .pinky: isExtended(pip: 18, tip: 20),
        ]
    }

    var isPeace: Bool {
        let fingers = extendedFingers
        return fingers[.index] == true
            && fingers[.middle] == true
            && fingers[.ring] == false
            && fingers[.pinky] == false
    }

    var isThree: Bool {
        let fingers = extendedFingers
        return fingers[.index] == true
            && fingers[.middle] == true
            && fingers[.ring] == true
            && fingers[.pinky] == false
    }

    var isOpenPalm: Bool {
        extendedFingers.allSatisfy(\.value)
    }

    var isFive: Bool {
        guard isOpenPalm else { return false }
        let first = vector(from: points[2], to: points[3])
        let second = vector(from: points[4], to: points[3])
        let lengths = hypot(first.x, first.y) * hypot(second.x, second.y)
        guard lengths > 0.000000001 else { return false }
        let cosine = max(min(
            (first.x * second.x + first.y * second.y) / lengths,
            1
        ), -1)
        return acos(cosine) * 180 / .pi >= 145
    }

    var isFist: Bool {
        !extendedFingers.contains(where: \.value)
    }

    /// Index finger extended and every other finger curled.
    var isIndexOnly: Bool {
        let fingers = extendedFingers
        return fingers[.index] == true
            && fingers[.middle] == false
            && fingers[.ring] == false
            && fingers[.pinky] == false
    }

    var isIndexExtended: Bool {
        extendedFingers[.index] == true
    }

    var pointingDirection: String? {
        let fingers = extendedFingers
        guard fingers[.index] == true,
              fingers[.middle] == false,
              fingers[.ring] == false,
              fingers[.pinky] == false else {
            return nil
        }

        let dx = (points[8].x - points[5].x) * 640
        let dy = (points[8].y - points[5].y) * 480
        let length = hypot(dx, dy)
        guard size > 0.000001, length / size >= 0.55 else { return nil }

        if abs(dx) > abs(dy) * 1.2 {
            return dx > 0 ? "point_right" : "point_left"
        }
        if abs(dy) > abs(dx) * 1.2 {
            return dy > 0 ? "point_down" : "point_up"
        }
        return nil
    }

    var size: CGFloat {
        Self.distance(points[0], points[9])
    }

    var pinchRatio: CGFloat {
        Self.distance(points[4], points[8]) / max(size, 0.000001)
    }

    var pinchConfidence: Float {
        min(confidences[4], confidences[8])
    }

    static func distance(_ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
        hypot((lhs.x - rhs.x) * 640, (lhs.y - rhs.y) * 480)
    }

    private func isExtended(pip: Int, tip: Int) -> Bool {
        Self.distance(points[0], points[tip]) > Self.distance(points[0], points[pip]) * 1.15
    }

    private func vector(from lhs: CGPoint, to rhs: CGPoint) -> CGPoint {
        CGPoint(x: lhs.x - rhs.x, y: lhs.y - rhs.y)
    }

    private static let joints: [VNHumanHandPoseObservation.JointName] = [
        .wrist,
        .thumbCMC, .thumbMP, .thumbIP, .thumbTip,
        .indexMCP, .indexPIP, .indexDIP, .indexTip,
        .middleMCP, .middlePIP, .middleDIP, .middleTip,
        .ringMCP, .ringPIP, .ringDIP, .ringTip,
        .littleMCP, .littlePIP, .littleDIP, .littleTip,
    ]
}

private enum Finger {
    case index, middle, ring, pinky
}
