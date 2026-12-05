//
//  GestureMappingView.swift
//  lazyvixy
//

import AppKit
import SwiftUI

struct GestureMappingView: View {
    @ObservedObject var state: NotchState
    @ObservedObject private var store: GestureProfileStore

    @State private var target: GestureTarget?
    @State private var editing: GestureDescriptor?
    @State private var apiKeyDraft = ""
    @State private var hasGeminiKey = GeminiKeychain.hasKey
    @State private var geminiVoice = UserDefaults.standard.string(
        forKey: "lazyvixy.geminiVoice"
    ) ?? "Kore"
    @State private var keyMessage: String?
    @State private var screenAccess = CGPreflightScreenCaptureAccess()

    private static let geminiVoices = [
        "Kore",
        "Aoede",
        "Puck",
        "Zephyr",
        "Charon",
        "Fenrir",
    ]

    private let onStartCalibration: () -> Void
    private let onCancelCalibration: () -> Void

    init(
        state: NotchState,
        onStartCalibration: @escaping () -> Void = {},
        onCancelCalibration: @escaping () -> Void = {}
    ) {
        self.state = state
        self.onStartCalibration = onStartCalibration
        self.onCancelCalibration = onCancelCalibration
        _store = ObservedObject(wrappedValue: state.profiles)
    }

    var body: some View {
        if state.isCalibrating {
            calibrationPanel
        } else if let editing {
            GestureMappingEditor(
                gesture: editing,
                store: store,
                target: target,
                onDone: { self.editing = nil }
            )
        } else {
            mappingList
        }
    }

    private var mappingList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("GESTURE CONTROLS")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .tracking(1.1)
                        .foregroundStyle(.white.opacity(0.35))

                    Text(contextTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }

                Spacer()

                Button(action: onStartCalibration) {
                    HStack(spacing: 4) {
                        Image(systemName: "scope")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Calibrate")
                            .font(.system(size: 8.5, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.58))
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                    )
                }
                .buttonStyle(.plain)
                .help("Calibrate pinch sensitivity and scroll range to your hand")

                Button {
                    refreshTarget()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("Refresh the current app and website")
            }

            if !state.canPostInput {
                accessibilityBanner
            }

            aiSettings

            Text("Global commands always run · assign the rest yourself")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.24))

            Text("Site overrides app, app overrides default")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.24))

            if let error = store.lastError {
                Text(error)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Color(hex: 0xFF7A7A).opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    listLabel("GLOBAL")
                    ForEach(GestureDescriptor.globalCommands) { gesture in
                        row(for: gesture)
                    }

                    listLabel("YOUR MAPPINGS")
                        .padding(.top, 6)
                    ForEach(GestureDescriptor.mappable) { gesture in
                        row(for: gesture)
                    }
                }
                .padding(.trailing, 3)
            }
            .scrollIndicators(.never)
            .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            refreshTarget()
            hasGeminiKey = GeminiKeychain.hasKey
            screenAccess = CGPreflightScreenCaptureAccess()
        }
        .onChange(of: state.contextRevision) { _, _ in
            refreshTarget()
        }
        .onChange(of: state.isExpanded) { _, expanded in
            if expanded {
                hasGeminiKey = GeminiKeychain.hasKey
                screenAccess = CGPreflightScreenCaptureAccess()
            }
        }
    }

    private var aiSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x6AC8FF))
                Text("ASK AI · LIVE")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .tracking(1.0)
                    .foregroundStyle(.white.opacity(0.35))

                Spacer(minLength: 0)

                if hasGeminiKey {
                    Menu {
                        ForEach(Self.geminiVoices, id: \.self) { voice in
                            Button {
                                geminiVoice = voice
                                UserDefaults.standard.set(voice, forKey: "lazyvixy.geminiVoice")
                            } label: {
                                if voice == geminiVoice {
                                    Label(voice, systemImage: "checkmark")
                                } else {
                                    Text(voice)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "waveform")
                                .font(.system(size: 8, weight: .semibold))
                            Text(geminiVoice)
                                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(Color(hex: 0x6AC8FF).opacity(0.85))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color(hex: 0x6AC8FF).opacity(0.10))
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Choose Gemini Live voice")

                    Button {
                        GeminiKeychain.delete()
                        hasGeminiKey = false
                        apiKeyDraft = ""
                        keyMessage = "Gemini key removed"
                    } label: {
                        Text("Remove")
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(.white.opacity(0.3))
                    }
                    .buttonStyle(.plain)
                }
            }

            if hasGeminiKey {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color(hex: 0xB9E66A))
                    Text("Gemini Live key saved · two-hand 1 toggles AI")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.42))
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: 6) {
                    SecureField("Gemini API key", text: $apiKeyDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.055))
                        )
                        .onSubmit(saveGeminiKey)

                    Button("Paste", action: pasteGeminiKey)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.045))
                        )
                        .buttonStyle(.plain)

                    Button("Save", action: saveGeminiKey)
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                        )
                        .buttonStyle(.plain)
                }

                Text("aistudio.google.com/apikey · stored in Keychain")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.white.opacity(0.24))
            }

            if let keyMessage {
                Text(keyMessage)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(Color(hex: 0x6AC8FF).opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !screenAccess {
                Button(action: requestScreenAccess) {
                    HStack(spacing: 7) {
                        Image(systemName: "rectangle.dashed.badge.record")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(hex: 0xFFBD66).opacity(0.9))

                        VStack(alignment: .leading, spacing: 1) {
                            Text("Screen Recording is off")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.72))
                            Text("Click to allow · needed to see what you point at")
                                .font(.system(size: 8))
                                .foregroundStyle(.white.opacity(0.38))
                        }

                        Spacer(minLength: 0)

                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.32))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(hex: 0xFFBD66).opacity(0.07))
                    )
                }
                .buttonStyle(.plain)
                .help("Allow Screen Recording so Ask AI can capture the area you point at")
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(hex: 0x6AC8FF).opacity(0.10), lineWidth: 1)
        )
    }

    private func pasteGeminiKey() {
        guard let pasted = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !pasted.isEmpty else {
            keyMessage = "Clipboard is empty"
            return
        }
        apiKeyDraft = pasted
        saveGeminiKey()
    }

    private func saveGeminiKey() {
        guard GeminiKeychain.save(apiKeyDraft) else {
            keyMessage = "Enter a valid Gemini API key"
            return
        }
        hasGeminiKey = true
        apiKeyDraft = ""
        keyMessage = "Key saved · two-hand 1 toggles live AI"
    }

    private func requestScreenAccess() {
        keyMessage = "Requesting Screen Recording permission…"
        Task { @MainActor in
            let granted = await ScreenRegionCapture.requestAccess()
            screenAccess = granted || CGPreflightScreenCaptureAccess()
            if screenAccess {
                keyMessage = "Screen Recording is enabled"
            } else {
                if let url = URL(
                    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
                ) {
                    NSWorkspace.shared.open(url)
                }
                keyMessage = "Enable lazyvixy in Screen & System Audio Recording, then relaunch"
            }
        }
    }

    private var accessibilityBanner: some View {
        Button(action: openAccessibilitySettings) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xFFBD66).opacity(0.9))

                VStack(alignment: .leading, spacing: 1) {
                    Text("Scrolling needs Accessibility access")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                    Text("Click to open Privacy & Security, then enable lazyvixy")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.4))
                }

                Spacer(minLength: 0)

                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.35))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(hex: 0xFFBD66).opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Color(hex: 0xFFBD66).opacity(0.18), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("Open Accessibility settings")
    }

    private func openAccessibilitySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    private var calibrationIcon: String {
        switch state.calibrationStep {
        case 2: return "hand.point.up.left.fill"
        case 3: return "arrow.up.and.down"
        default: return "hand.raised.fill"
        }
    }

    private var calibrationPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                Text("CALIBRATION")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .tracking(1.1)
                    .foregroundStyle(.white.opacity(0.35))

                Spacer()

                Button("Cancel", action: onCancelCalibration)
                    .font(.system(size: 9, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.5))
            }

            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.035))
                    Circle()
                        .stroke(Color.white.opacity(0.09), lineWidth: 1)
                    Image(systemName: calibrationIcon)
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(Color(hex: 0xB9E66A).opacity(0.85))
                }
                .frame(width: 64, height: 64)

                VStack(alignment: .leading, spacing: 5) {
                    Text(state.calibrationStep > 0
                         ? "STEP \(state.calibrationStep) OF 3"
                         : "GETTING READY")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.28))

                    Text(state.calibrationTitle.isEmpty
                         ? "Calibrating"
                         : state.calibrationTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))

                    Text(state.calibrationDetail.isEmpty
                         ? "Hold your hand in front of the camera."
                         : state.calibrationDetail)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.42))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 7) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.07))
                        Capsule()
                            .fill(Color(hex: 0xB9E66A).opacity(0.82))
                            .frame(
                                width: max(
                                    3,
                                    proxy.size.width
                                        * min(max(state.calibrationProgress, 0), 1)
                                )
                            )
                    }
                }
                .frame(height: 4)

                Text("\(Int(state.calibrationProgress * 100))%")
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.26))
            }

            if let error = state.calibrationError {
                Text(error)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Color(hex: 0xFF7A7A).opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 6) {
                Label(
                    "Hold each pose until the bar fills.",
                    systemImage: "hand.raised.fill"
                )
                Label(
                    "Pinch sensitivity and scroll speed are saved on this Mac.",
                    systemImage: "checkmark.seal"
                )
            }
            .font(.system(size: 8.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.26))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func row(for gesture: GestureDescriptor) -> some View {
        GestureMappingRow(
            gesture: gesture,
            actionTitle: actionTitle(for: gesture),
            isEditable: isEditable(gesture),
            onEdit: { editing = gesture }
        )
    }

    private func listLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .semibold, design: .monospaced))
            .tracking(1)
            .foregroundStyle(.white.opacity(0.22))
    }

    private var contextTitle: String {
        guard let target else { return "Default mappings · no target app" }
        if let host = GestureProfileStore.urlHost(target.url) {
            return "\(target.app) · \(host)"
        }
        return target.app
    }

    private func actionTitle(for gesture: GestureDescriptor) -> String {
        if let globalAction = gesture.globalAction {
            return globalAction
        }
        let spec = target.map {
            store.resolve(gesture.id, target: $0)
        } ?? store.resolve(gesture.id, appName: "")
        return spec?.displayName ?? "Unassigned"
    }

    private func isEditable(_ gesture: GestureDescriptor) -> Bool {
        !gesture.isGlobal
    }

    private func refreshTarget() {
        let base = state.targetResolver.current()
        guard let base else {
            target = nil
            return
        }

        Task { @MainActor in
            let detectedURL = await Task.detached(priority: .userInitiated) {
                GestureProfileStore.focusedURL(pid: base.pid)
            }.value
            target = GestureTarget(
                pid: base.pid,
                app: base.app,
                bundleID: base.bundleID,
                url: base.url ?? detectedURL
            )
        }
    }
}

private struct GestureMappingRow: View {
    let gesture: GestureDescriptor
    let actionTitle: String
    let isEditable: Bool
    let onEdit: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Text(gesture.badge)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.62))
                .frame(width: 28, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.05))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(gesture.title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Text(gesture.hands)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.27))
                    .lineLimit(1)
            }
            .frame(width: 105, alignment: .leading)

            Spacer(minLength: 4)

            Text(actionTitle)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(
                    actionTitle == "Unassigned"
                        ? .white.opacity(0.25)
                        : Color(hex: 0xB9E66A).opacity(0.78)
                )
                .lineLimit(1)
                .frame(maxWidth: 115, alignment: .trailing)
                .help(actionTitle)

            if isEditable {
                Button("Edit", action: onEdit)
                    .font(.system(size: 9, weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.48))
                    .frame(width: 34, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.045))
                    )
            } else {
                Text("Global")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.white.opacity(0.22))
                    .frame(width: 40)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(0.024))
        )
    }
}

private enum EditorActionMode: String, CaseIterable, Identifiable {
    case named = "Named action"
    case custom = "Shortcut"

    var id: String { rawValue }
}

private struct GestureMappingEditor: View {
    let gesture: GestureDescriptor
    @ObservedObject var store: GestureProfileStore
    let target: GestureTarget?
    let onDone: () -> Void

    @State private var scope = GestureMappingScope.default
    @State private var mode = EditorActionMode.named
    @State private var namedAction = "next_tab"
    @State private var shortcut = ""
    @State private var error: String?
    @State private var isRecording = false
    @State private var eventMonitor: Any?

    private let namedActions = [
        "arrow_down", "arrow_up", "space",
        "previous_tab", "next_tab", "new_tab", "close_tab", "reopen_tab",
        "go_back", "go_forward", "reload", "address_bar", "find",
        "copy", "paste", "cut", "undo", "redo", "select_all", "save",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Button {
                    onDone()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("Back to gestures")

                VStack(alignment: .leading, spacing: 2) {
                    Text(gesture.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Text("Edit gesture action")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.3))
                }

                Spacer()

                Text(gesture.badge)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(hex: 0xB9E66A).opacity(0.8))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("APPLY TO")
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.28))

                Picker("Apply to", selection: $scope) {
                    Text("Default").tag(GestureMappingScope.default)
                    Text(target == nil ? "This app" : target!.app)
                        .tag(GestureMappingScope.app)
                        .disabled(target == nil)
                    Text(siteTitle)
                        .tag(GestureMappingScope.site)
                        .disabled(GestureProfileStore.urlHost(target?.url) == nil)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text(scopeExplanation)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.24))
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("ACTION")
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.28))

                Picker("Action type", selection: $mode) {
                    ForEach(EditorActionMode.allCases) { actionMode in
                        Text(actionMode.rawValue).tag(actionMode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                switch mode {
                case .named:
                    Picker("Named action", selection: $namedAction) {
                        ForEach(namedActions, id: \.self) { action in
                            Text(action.replacingOccurrences(of: "_", with: " ").capitalized)
                                .tag(action)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)

                case .custom:
                    HStack(spacing: 7) {
                        TextField("ctrl+shift+tab", text: $shortcut)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .disabled(isRecording)

                        Button(isRecording ? "Cancel" : "Record") {
                            isRecording ? stopRecording() : startRecording()
                        }
                    }

                    Text(isRecording
                         ? "Press your shortcut now, or Cancel to stop."
                         : "Press Record, then any shortcut. Single keys work too.")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.24))

                }
            }

            if let error {
                Text(error)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Color(hex: 0xFF7A7A).opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Button("Remove mapping") {
                    removeMapping()
                }
                .font(.system(size: 9.5, weight: .medium))
                .disabled(store.mapping(gesture.id, scope: scope, target: target) == nil)

                Spacer()

                Button("Cancel", action: onDone)
                    .font(.system(size: 9.5, weight: .medium))

                Button("Save") {
                    saveMapping()
                }
                .font(.system(size: 9.5, weight: .semibold))
                .keyboardShortcut(.return, modifiers: [.command])
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            scope = target == nil ? .default : .app
            loadDraft()
        }
        .onChange(of: scope) { _, _ in
            loadDraft()
        }
        .onDisappear(perform: stopRecording)
    }

    private var siteTitle: String {
        GestureProfileStore.urlHost(target?.url) ?? "This site"
    }

    private var scopeExplanation: String {
        switch scope {
        case .default:
            return "Used everywhere unless an app or website overrides it."
        case .app:
            return "Used throughout \(target?.app ?? "the selected app")."
        case .site:
            return "Used only on \(siteTitle), overriding app and default mappings."
        }
    }

    private func loadDraft() {
        error = nil
        let spec = store.mapping(gesture.id, scope: scope, target: target)
            ?? effectiveSpec()
        switch spec {
        case .named(let name):
            mode = .named
            namedAction = namedActions.contains(name) ? name : namedActions[0]
        case .keys(let keys):
            mode = .custom
            shortcut = keys.joined(separator: "+")
        case nil:
            mode = .named
        }
    }

    private func effectiveSpec() -> GestureActionSpec? {
        target.map {
            store.resolve(gesture.id, target: $0)
        } ?? store.resolve(gesture.id, appName: "")
    }

    private func saveMapping() {
        let spec: GestureActionSpec
        switch mode {
        case .named:
            spec = .named(namedAction)
        case .custom:
            let keys = shortcut.split(separator: "+", omittingEmptySubsequences: true).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            guard let parsed = GestureActionSpec(jsonValue: keys), parsed.hasValidShortcut else {
                error = "Enter a valid shortcut, such as ctrl+shift+tab."
                return
            }
            spec = parsed
        }

        do {
            try store.setMapping(gesture.id, to: spec, scope: scope, target: target)
            onDone()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func removeMapping() {
        do {
            try store.setMapping(gesture.id, to: nil, scope: scope, target: target)
            onDone()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func startRecording() {
        error = nil
        isRecording = true
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let key = ShortcutKeyNames[event.keyCode] else {
                error = "That key is not supported yet. Try another shortcut."
                return nil
            }

            var keys: [String] = []
            if event.modifierFlags.contains(.control) { keys.append("ctrl") }
            if event.modifierFlags.contains(.option) { keys.append("opt") }
            if event.modifierFlags.contains(.shift) { keys.append("shift") }
            if event.modifierFlags.contains(.command) { keys.append("cmd") }
            keys.append(key)
            shortcut = keys.joined(separator: "+")
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        eventMonitor = nil
        isRecording = false
    }
}

private let ShortcutKeyNames: [UInt16: String] = [
    0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x",
    8: "c", 9: "v", 11: "b", 12: "q", 13: "w", 14: "e", 15: "r",
    16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
    23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
    30: "]", 31: "o", 32: "u", 33: "[", 34: "i", 35: "p",
    36: "return", 37: "l", 38: "j", 39: "'", 40: "k", 41: ";",
    42: "\\", 43: ",", 44: "/", 45: "n", 46: "m", 47: ".",
    48: "tab", 49: "space", 50: "`", 51: "delete", 53: "escape",
    115: "home", 116: "pageup", 117: "forwarddelete", 119: "end",
    121: "pagedown", 123: "left", 124: "right", 125: "down", 126: "up",
]
