//
//  NotchWindowController.swift
//  lazyvixy
//

import AppKit
import ApplicationServices
import SwiftUI

final class NotchPanel: NSPanel {
    var onPointerDown: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(
        _ frameRect: NSRect,
        to screen: NSScreen?
    ) -> NSRect {
        // Allow the panel to sit over the menu bar and physical notch.
        frameRect
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            onPointerDown?()
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "v":
                return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
            case "c":
                return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
            case "x":
                return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
            case "a":
                return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class NotchHostingView<Content: View>: NSHostingView<Content> {
    var onHoverChanged: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [
                .mouseEnteredAndExited,
                .activeAlways,
                .inVisibleRect,
            ],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

@MainActor
final class NotchWindowController {
    private let state: NotchState
    private let panel: NotchPanel
    private let gestureEngine = GestureEngine()
    private let askAIEngine = AskAIEngine()
    private var screenObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var hoverCanExpand = true
    private var collapseTask: Task<Void, Never>?

    init() {
        let state = NotchState()
        let screen = Self.preferredScreen()
        state.notchInset = Self.notchInset(for: screen)
        state.notchWidth = Self.notchWidth(for: screen)
        self.state = state

        let initialFrame = Self.panelFrame(expanded: false, screen: screen)
        let panel = NotchPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.panel = panel

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.sharingType = .readOnly
        panel.hasShadow = false
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.worksWhenModal = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        panel.level = .statusBar
        panel.onPointerDown = { [weak self] in
            guard let self else { return }
            self.state.isPinned = true
            if !self.state.isExpanded {
                self.setExpanded(true)
            }
        }

        let root = ContentView(
            state: state,
            onToggle: { [weak self] in self?.toggle() },
            onQuit: { NSApp.terminate(nil) },
            onStartCalibration: { [weak self] in self?.startCalibration() },
            onCancelCalibration: { [weak self] in self?.cancelCalibration() }
        )
        let hostingView = NotchHostingView(rootView: root)
        hostingView.frame = NSRect(origin: .zero, size: initialFrame.size)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.onHoverChanged = { [weak self] hovering in
            self?.handleHover(hovering)
        }
        panel.contentView = hostingView

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reposition()
            }
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
            [weak self] event in
            guard let self,
                  event.keyCode == 53,
                  self.state.isExpanded else {
                return event
            }
            if self.state.isCalibrating {
                self.gestureEngine.cancelCalibration()
            }
            self.setExpanded(false)
            return nil
        }

        gestureEngine.onStatus = { [weak self] status in
            self?.state.updateTrackingStatus(status)
        }
        gestureEngine.onGesture = { [weak self] gesture in
            self?.state.updateGesture(id: gesture)
        }
        gestureEngine.onCameraActive = { [weak self] active in
            self?.state.updateCameraActive(active)
        }
        gestureEngine.onTrigger = { [weak self] gesture in
            self?.handleGesture(gesture)
        }
        gestureEngine.onRefreshContext = { [weak self] in
            self?.state.refreshContext()
        }
        gestureEngine.onCalibrationEvent = { [weak self] event in
            self?.handleCalibrationEvent(event)
        }
        gestureEngine.onInputPermission = { [weak self] trusted in
            self?.state.canPostInput = trusted
        }
        gestureEngine.onPaused = { [weak self] paused in
            self?.state.isPaused = paused
        }
        gestureEngine.onPointerMode = { [weak self] on in
            guard let self else { return }
            self.state.isPointerMode = on
            if on {
                self.collapseTask?.cancel()
                if self.state.isExpanded {
                    self.setExpanded(false)
                }
            }
        }
        gestureEngine.onAskAIMode = { [weak self] on in
            guard let self else { return }
            self.state.isAskAIMode = on
            self.askAIEngine.setActive(on)
            if on {
                self.collapseTask?.cancel()
                if self.state.isExpanded {
                    self.setExpanded(false)
                }
            }
        }
        gestureEngine.onAskAIPointer = { [weak self] point in
            self?.askAIEngine.updatePointer(point)
        }
        askAIEngine.onPhase = { [weak self] phase in
            self?.state.askAIPhase = phase
        }
        askAIEngine.onMessage = { [weak self] message in
            self?.state.askAIMessage = message
        }
        askAIEngine.onRequestStop = { [weak self] in
            self?.gestureEngine.setAskAIMode(false)
        }
        gestureEngine.start()
    }

    deinit {
        collapseTask?.cancel()
        Task { @MainActor [gestureEngine] in
            gestureEngine.stop()
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
    }

    func stop() {
        collapseTask?.cancel()
        askAIEngine.setActive(false)
        gestureEngine.stop()
    }

    func show() {
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    private func toggle() {
        setExpanded(!state.isExpanded)
    }

    private func startCalibration() {
        guard state.isCameraActive else {
            state.actionMessage = "Camera isn't ready · try again in a moment"
            return
        }
        state.calibrationError = nil
        gestureEngine.startCalibration()
    }

    private func cancelCalibration() {
        gestureEngine.cancelCalibration()
    }

    private func handleCalibrationEvent(_ event: CalibrationEvent) {
        switch event {
        case .started:
            state.isCalibrating = true
            state.calibrationError = nil
            state.calibrationStep = 0
            state.calibrationTitle = ""
            state.calibrationDetail = ""
            state.calibrationProgress = 0

        case let .step(index, title, detail):
            state.calibrationStep = index
            state.calibrationTitle = title
            state.calibrationDetail = detail
            state.calibrationProgress = 0

        case let .progress(value):
            state.updateCalibrationProgress(value)

        case .finished:
            state.isCalibrating = false
            state.calibrationProgress = 1
            state.actionMessage = "Calibration saved · tuned to your hand"

        case .cancelled:
            state.isCalibrating = false
            state.calibrationProgress = 0
            state.actionMessage = "Calibration cancelled"

        case let .failed(message):
            state.isCalibrating = false
            state.calibrationProgress = 0
            state.calibrationError = message
            state.actionMessage = message
        }
    }

    private func handleGesture(_ gesture: String) {
        guard let baseTarget = state.targetResolver.current() else {
            state.actionMessage = "\(gesture): no target app"
            return
        }

        state.actionMessage = "Resolving \(gesture)…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let pid = baseTarget.pid
            let detectedURL = await Task.detached(priority: .userInitiated) {
                GestureProfileStore.focusedURL(pid: pid)
            }.value
            let target = GestureTarget(
                pid: baseTarget.pid,
                app: baseTarget.app,
                bundleID: baseTarget.bundleID,
                url: baseTarget.url ?? detectedURL
            )
            let store = self.state.profiles
            guard let spec = store.resolve(gesture, target: target) else {
                self.state.actionMessage = "\(gesture): no mapping for \(target.app)"
                return
            }

            let result = store.execute(spec, target: target)
            self.state.actionMessage = "\(gesture): \(result.message)"
        }
    }

    private func handleHover(_ hovering: Bool) {
        if state.isPointerMode {
            collapseTask?.cancel()
            return
        }

        withAnimation(.easeOut(duration: 0.16)) {
            state.isHovering = hovering
        }

        if hovering {
            collapseTask?.cancel()
            collapseTask = nil
            guard hoverCanExpand else { return }
            hoverCanExpand = false
            if !state.isExpanded {
                setExpanded(true)
            }
        } else {
            hoverCanExpand = true
            guard state.isExpanded, !state.isPinned else { return }
            collapseTask?.cancel()
            collapseTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                while !Task.isCancelled {
                    guard let self else { return }
                    if self.state.isPinned || !self.state.isExpanded {
                        return
                    }
                    if !self.pointerInsidePanel {
                        self.setExpanded(false)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
    }

    private func setExpanded(_ expanded: Bool) {
        guard expanded != state.isExpanded else { return }
        if !expanded {
            if state.isCalibrating {
                gestureEngine.cancelCalibration()
            }
            state.isPinned = false
        }

        if expanded {
            state.usesExpandedFrame = true
            panel.setFrame(
                Self.panelFrame(expanded: true, screen: Self.preferredScreen()),
                display: true
            )
        }

        let animation = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil
            : NotchMotion.animation(expanding: expanded)
        withAnimation(animation) {
            state.isExpanded = expanded
        }

        if !expanded {
            // Keep the window large until the content has finished shrinking,
            // then remove the oversized transparent area so it cannot block
            // clicks on the app underneath.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
                guard let self, !self.state.isExpanded else { return }
                self.state.usesExpandedFrame = false
                self.panel.setFrame(
                    Self.panelFrame(expanded: false, screen: Self.preferredScreen()),
                    display: true
                )
            }
        }
    }

    private func reposition() {
        let screen = Self.preferredScreen()
        state.notchInset = Self.notchInset(for: screen)
        state.notchWidth = Self.notchWidth(for: screen)
        panel.setFrame(
            Self.panelFrame(expanded: state.isExpanded, screen: screen),
            display: true
        )
    }

    /// The panel is exactly as large as the visible content. This keeps the
    /// collapsed window inside the menu bar instead of leaving a transparent
    /// rectangle over the app underneath.
    private var pointerInsidePanel: Bool {
        panel.frame.contains(NSEvent.mouseLocation)
    }

    private static func preferredScreen() -> NSScreen? {
        NSScreen.main ?? NSScreen.screens.first
    }

    private static func notchInset(for screen: NSScreen?) -> CGFloat {
        guard let screen else { return 0 }
        return max(
            screen.auxiliaryTopLeftArea?.height ?? 0,
            screen.auxiliaryTopRightArea?.height ?? 0
        )
    }

    private static func notchWidth(for screen: NSScreen?) -> CGFloat {
        guard let screen,
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea else {
            return 0
        }
        return max(0, screen.frame.width - left.width - right.width)
    }

    private static func panelFrame(expanded: Bool, screen: NSScreen?) -> NSRect {
        guard let screen else {
            return NSRect(
                origin: .zero,
                size: expanded ? NotchMetrics.expanded : .zero
            )
        }

        let notchWidth = Self.notchWidth(for: screen)
        let barHeight = NotchMetrics.barHeight(
            notchInset: notchInset(for: screen)
        )
        let width = expanded
            ? NotchMetrics.expanded.width
            : NotchMetrics.barWidth(notchWidth: notchWidth)
        let height = expanded
            ? NotchMetrics.expanded.height + barHeight
            : barHeight
        let x: CGFloat
        if expanded || notchWidth == 0 {
            x = screen.frame.midX - width / 2
        } else {
            // Flush with the left edge of the physical notch; extend only to
            // the right so the left menu bar stays completely untouched.
            x = screen.frame.midX - notchWidth / 2
        }
        return NSRect(
            x: x,
            y: screen.frame.maxY - height,
            width: width,
            height: height
        )
    }
}
