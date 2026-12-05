//
//  ContentView.swift
//  lazyvixy
//

import AppKit
import Combine
import SwiftUI

struct GestureDescriptor: Identifiable, Hashable {
    let id: String
    let title: String
    let badge: String
    let hands: String
    /// Set for commands the app runs itself. Global commands always work and
    /// are never resolved through a user profile.
    let globalAction: String?

    var isGlobal: Bool { globalAction != nil }

    init(
        id: String,
        title: String,
        badge: String,
        hands: String,
        globalAction: String? = nil
    ) {
        self.id = id
        self.title = title
        self.badge = badge
        self.hands = hands
        self.globalAction = globalAction
    }

    static let all: [GestureDescriptor] = [
        .init(
            id: "peace",
            title: "Peace sign",
            badge: "✌",
            hands: "One hand",
            globalAction: "Scroll up / down"
        ),
        .init(
            id: "five",
            title: "Five fingers",
            badge: "5",
            hands: "One hand",
            globalAction: "Refresh context"
        ),
        .init(
            id: "pause_toggle",
            title: "Pause / Resume",
            badge: "55",
            hands: "Two hands",
            globalAction: "Pauses or resumes detection"
        ),
        .init(
            id: "ask_ai",
            title: "Ask AI",
            badge: "11",
            hands: "Two hands",
            globalAction: "Live voice assistant · point & ask"
        ),
        .init(
            id: "pointer_toggle",
            title: "Pointer mode",
            badge: "22",
            hands: "Two hands",
            globalAction: "Move cursor · other hand pinches"
        ),
        .init(id: "point_left", title: "Point left", badge: "←", hands: "One hand"),
        .init(id: "point_right", title: "Point right", badge: "→", hands: "One hand"),
        .init(id: "point_up", title: "Point up", badge: "↑", hands: "One hand"),
        .init(id: "point_down", title: "Point down", badge: "↓", hands: "One hand"),
        .init(id: "two_palms", title: "Two palms", badge: "2P", hands: "Two hands"),
        .init(id: "clap", title: "Clap", badge: "CL", hands: "Two hands"),
        .init(id: "pinch_apart", title: "Pinch apart", badge: "PA", hands: "Two hands"),
        .init(id: "pinch_together", title: "Pinch together", badge: "PT", hands: "Two hands"),
        .init(id: "two_fists", title: "Two fists", badge: "2F", hands: "Two hands"),
    ]

    static var globalCommands: [GestureDescriptor] {
        all.filter(\.isGlobal)
    }

    static var mappable: [GestureDescriptor] {
        all.filter { !$0.isGlobal }
    }
}

@MainActor
final class NotchState: ObservableObject {
    @Published var isExpanded = false
    @Published var usesExpandedFrame = false
    @Published var notchInset: CGFloat = 0
    @Published var notchWidth: CGFloat = 0
    @Published var currentGesture: GestureDescriptor?
    @Published var trackingStatus = "Starting camera…"
    @Published var isCameraActive = false
    @Published var isHovering = false
    @Published var actionMessage = ""
    @Published var contextRevision = 0
    @Published var isCalibrating = false
    @Published var calibrationStep = 0
    @Published var calibrationTitle = ""
    @Published var calibrationDetail = ""
    @Published var calibrationProgress = 0.0
    @Published var calibrationError: String?
    @Published var canPostInput = true
    @Published var isPaused = false
    @Published var isPointerMode = false
    @Published var isAskAIMode = false
    @Published var askAIPhase: AskAIPhase = .idle
    @Published var askAIMessage = ""
    /// A click keeps the panel open until it is explicitly collapsed.
    var isPinned = false
    let availableGestures = GestureDescriptor.all
    let profiles = GestureProfileStore()
    let targetResolver = GestureTargetResolver()

    func updateGesture(id: String?) {
        guard currentGesture?.id != id else { return }
        currentGesture = availableGestures.first { $0.id == id }
    }

    func updateTrackingStatus(_ status: String) {
        guard trackingStatus != status else { return }
        trackingStatus = status
    }

    func updateCameraActive(_ active: Bool) {
        guard isCameraActive != active else { return }
        isCameraActive = active
    }

    func refreshContext() {
        profiles.reload()
        contextRevision += 1
        actionMessage = profiles.lastError ?? "Gesture context refreshed"
    }

    func updateCalibrationProgress(_ value: Double) {
        let clamped = min(max(value, 0), 1)
        guard abs(calibrationProgress - clamped) > 0.001 else { return }
        calibrationProgress = clamped
    }
}

struct ContentView: View {
    @ObservedObject var state: NotchState
    var onToggle: () -> Void
    var onQuit: () -> Void
    var onStartCalibration: () -> Void = {}
    var onCancelCalibration: () -> Void = {}

    private var barHeight: CGFloat {
        NotchMetrics.barHeight(notchInset: state.notchInset)
    }

    private var width: CGFloat {
        state.isExpanded
            ? NotchMetrics.expanded.width
            : NotchMetrics.barWidth(notchWidth: state.notchWidth)
    }

    private var height: CGFloat {
        state.isExpanded
            ? NotchMetrics.expanded.height + barHeight
            : barHeight
    }

    private var shape: NotchShape {
        NotchShape(
            bottomRadius: state.isExpanded
                ? NotchMotion.expandedRadius
                : NotchMotion.collapsedRadius,
            topRadius: 0
        )
    }

    private var collapsedOffsetX: CGFloat {
        (!state.isExpanded && state.usesExpandedFrame)
            ? NotchMetrics.collapsedCenterOffset(notchWidth: state.notchWidth)
            : 0
    }

    var body: some View {
        ZStack(alignment: .top) {
            background

            VStack(spacing: 0) {
                NotchBar(
                    state: state,
                    isExpanded: state.isExpanded,
                    onToggle: onToggle,
                    onQuit: onQuit
                )
                .frame(height: barHeight)

                if state.isExpanded {
                    ExpandedNotchView(
                        state: state,
                        onStartCalibration: onStartCalibration,
                        onCancelCalibration: onCancelCalibration
                    )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(
                            .asymmetric(
                                insertion: .opacity.combined(with: .offset(y: -5)),
                                removal: .opacity
                            )
                        )
                }
            }
            .frame(width: width, height: height, alignment: .top)
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay {
            if state.isExpanded {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            .clear,
                            Color.white.opacity(0.08),
                            Color.white.opacity(0.06),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            }
        }
        .contentShape(shape)
        .offset(x: collapsedOffsetX)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("lazyvixy notch")
    }

    private var background: some View {
        ZStack {
            Color.black

            if state.isExpanded {
                MeshBackdrop()
                    .transition(.opacity)
            }

            LinearGradient(
                colors: [
                    Color.white.opacity(state.isExpanded ? 0.035 : 0),
                    .clear,
                ],
                startPoint: .top,
                endPoint: .center
            )
        }
    }
}

/// The black strip around the physical notch. It is the visible part of the
/// collapsed panel, so it uses the menu bar height instead of adding a separate
/// row underneath the notch.
private struct NotchBar: View {
    @ObservedObject var state: NotchState
    let isExpanded: Bool
    var onToggle: () -> Void
    var onQuit: () -> Void

    private var statusColor: Color {
        if state.isPaused { return Color(hex: 0xFFBD66) }
        return state.isCameraActive ? Color(hex: 0xB9E66A) : Color(hex: 0xFFBD66)
    }

    private var calibrationTitle: String {
        state.calibrationStep > 0
            ? "Calibrating \(state.calibrationStep)/3"
            : "Calibrating…"
    }

    var body: some View {
        Group {
            if isExpanded {
                HStack(spacing: 0) {
                    leftEar
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Color.clear
                        .frame(width: state.notchWidth)

                    rightEar
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.horizontal, 16)
            } else {
                HStack(spacing: 0) {
                    if state.notchWidth > 0 {
                        Color.clear
                            .frame(width: state.notchWidth)
                    }

                    HStack(spacing: 7) {
                        collapsedStatus
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, state.notchWidth > 0 ? 10 : 14)
                    .padding(.trailing, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private var statusDot: some View {
        Circle()
            .fill(statusColor)
            .frame(width: 5, height: 5)
            .shadow(color: statusColor.opacity(0.65), radius: 4)
    }

    private var leftEar: some View {
        HStack(spacing: 7) {
            statusDot

            Text("lazyvixy")
                .font(.system(size: 11.5, weight: .semibold))
                .tracking(0.1)
                .foregroundStyle(.white.opacity(0.9))

            Text("manual gesture control")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.3))
                .lineLimit(1)
                .transition(.opacity)

            Spacer(minLength: 0)
        }
        .padding(.leading, 2)
    }

    private var rightEar: some View {
        Group {
            if isExpanded {
                HStack(spacing: 2) {
                    Spacer(minLength: 0)

                    HStack(spacing: 7) {
                        collapsedStatus
                    }

                    Rectangle()
                        .fill(Color.white.opacity(0.09))
                        .frame(width: 1, height: 13)
                        .padding(.horizontal, 5)

                    Button(action: onQuit) {
                        Image(systemName: "power")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.3))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("Quit")

                    Button(action: onToggle) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.5))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("Collapse")
                }
                .transition(.opacity)
            } else {
                HStack(spacing: 7) {
                    Spacer(minLength: 0)
                    collapsedStatus
                }
                .transition(.opacity)
            }
        }
        .padding(.trailing, 2)
    }

    @ViewBuilder
    private var collapsedStatus: some View {
        if state.isCalibrating {
            Image(systemName: "scope")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(hex: 0xB9E66A))

            Text(calibrationTitle)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        } else if state.isPaused {
            Image(systemName: "pause.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Color(hex: 0xFFBD66))

            Text("Paused · 5+5")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        } else if state.isAskAIMode {
            AskAILoaderView(phase: state.askAIPhase)

            VStack(alignment: .leading, spacing: 0) {
                Text("AI LIVE")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(hex: 0x6AC8FF))
                Text(state.askAIPhase.label)
                    .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
            }

            Image(systemName: "waveform")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(
                    Color(hex: 0x6AC8FF)
                        .opacity(state.askAIPhase == .speaking ? 0.95 : 0.45)
                )
                .symbolEffect(
                    .variableColor.iterative,
                    options: .repeating,
                    isActive: state.askAIPhase.isWorking
                )
        } else if state.isPointerMode {
            Image(systemName: "cursorarrow.motionlines")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(hex: 0x6AC8FF))

            Text("Pointer · pinch to click")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        } else if let gesture = state.currentGesture {
            Text(gesture.badge)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color(hex: 0xB9E66A))
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                )

            Text(gesture.title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
        } else {
            Circle()
                .fill(statusColor)
                .frame(width: 5, height: 5)
                .shadow(color: statusColor.opacity(0.65), radius: 4)

            Text(state.trackingStatus)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.38))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

private struct ExpandedNotchView: View {
    @ObservedObject var state: NotchState
    var onStartCalibration: () -> Void
    var onCancelCalibration: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            divider
            bodyContent
            Spacer(minLength: 0)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Button("Refresh gesture context") {
                state.refreshContext()
            }
            .keyboardShortcut("r", modifiers: [])
            .hidden()
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.07))
            .frame(height: 1)
    }

    private var bodyContent: some View {
        HStack(alignment: .top, spacing: 0) {
            currentGesture
                .frame(width: 176, alignment: .leading)

            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(width: 1)
                .padding(.vertical, 2)

            panelContent
                .padding(.leading, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var currentGesture: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionLabel("CURRENT")

            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.035))
                Circle()
                    .stroke(Color.white.opacity(0.09), lineWidth: 1)

                if let gesture = state.currentGesture {
                    Text(gesture.badge)
                        .font(.system(size: 24, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(hex: 0xB9E66A))
                } else {
                    Image(systemName: "hand.point.up.left.fill")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.white.opacity(0.16))
                }
            }
            .frame(width: 82, height: 82)

            VStack(alignment: .leading, spacing: 3) {
                Text(state.currentGesture?.title ?? "None")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(state.currentGesture == nil ? 0.38 : 0.9))

                Text(
                    state.currentGesture?.globalAction
                        ?? state.currentGesture?.hands
                        ?? state.trackingStatus
                )
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.3))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !state.actionMessage.isEmpty {
                Text(state.actionMessage)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color(hex: 0xB9E66A).opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if state.isAskAIMode, !state.askAIMessage.isEmpty {
                Text(state.askAIMessage)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color(hex: 0x6AC8FF).opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            Label(
                state.isCameraActive ? "Camera active" : "Camera unavailable",
                systemImage: state.isCameraActive ? "video.fill" : "video.slash.fill"
            )
            .font(.system(size: 8.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.22))
        }
    }

    private var panelContent: some View {
        GestureMappingView(
            state: state,
            onStartCalibration: onStartCalibration,
            onCancelCalibration: onCancelCalibration
        )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([
                    state.profiles.path,
                ])
            } label: {
                Text("gestures.json")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.3))
            }
            .buttonStyle(.plain)
            .help("Reveal the active gesture profile in Finder")

            Spacer()

            Text(state.isCalibrating ? "esc cancels calibration" : "r refresh · esc")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.24))
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .tracking(1.1)
            .foregroundStyle(.white.opacity(0.27))
    }
}

private struct AskAILoaderView: View {
    let phase: AskAIPhase

    @State private var spinning = false

    private var isSpinning: Bool {
        phase == .connecting
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color(hex: 0x6AC8FF).opacity(0.18), lineWidth: 2)

            if isSpinning {
                Circle()
                    .trim(from: 0, to: 0.34)
                    .stroke(
                        Color(hex: 0x6AC8FF),
                        style: StrokeStyle(lineWidth: 2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .animation(
                        .linear(duration: 0.85).repeatForever(autoreverses: false),
                        value: spinning
                    )
            } else if phase == .listening || phase == .speaking {
                Circle()
                    .stroke(
                        Color(hex: 0x6AC8FF).opacity(phase == .speaking ? 1.0 : 0.55),
                        style: StrokeStyle(lineWidth: 2, lineCap: .round)
                    )
            }

            Image(systemName: phase == .listening ? "mic.fill" : "sparkles")
                .font(.system(size: 6.5, weight: .bold))
                .foregroundStyle(Color(hex: 0x6AC8FF))
        }
        .frame(width: 15, height: 15)
        .onAppear {
            spinning = isSpinning
        }
        .onChange(of: isSpinning) { _, active in
            spinning = active
        }
    }
}

#Preview("Collapsed") {
    let state = NotchState()
    state.notchInset = 37
    state.notchWidth = 200
    return ContentView(state: state, onToggle: {}, onQuit: {})
        .frame(width: 520, height: 37)
        .padding(40)
        .background(Color(hex: 0x191A1C))
}

#Preview("Expanded") {
    let state = NotchState()
    state.notchInset = 37
    state.notchWidth = 200
    state.isExpanded = true
    return ContentView(state: state, onToggle: {}, onQuit: {})
        .frame(width: 640, height: 437)
        .padding(40)
        .background(Color(hex: 0x191A1C))
}

#Preview("Calibrating") {
    let state = NotchState()
    state.notchInset = 37
    state.notchWidth = 200
    state.isExpanded = true
    state.isCalibrating = true
    state.calibrationStep = 2
    state.calibrationTitle = "Pinch"
    state.calibrationDetail = "Touch your thumb and index finger together and hold."
    state.calibrationProgress = 0.55
    return ContentView(state: state, onToggle: {}, onQuit: {})
        .frame(width: 640, height: 437)
        .padding(40)
        .background(Color(hex: 0x191A1C))
}
