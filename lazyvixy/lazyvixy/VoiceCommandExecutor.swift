//
//  VoiceCommandExecutor.swift
//  lazyvixy
//

import AppKit
import ApplicationServices
import Foundation
import os

private let toolLog = Logger(subsystem: "lazyvixy.lazyvixy", category: "VoiceTools")

struct GeminiToolCall {
    let id: String
    let name: String
    let args: [String: Any]
}

struct GeminiToolResponse {
    let id: String
    let name: String
    let response: [String: Any]
}

/// Declares and executes macOS voice control actions requested by Gemini Live
/// tool calls while Ask AI mode is active.
@MainActor
enum VoiceCommandExecutor {
    static let functionDeclarations: [[String: Any]] = [
        [
            "name": "open_app",
            "description": "Open or focus a macOS application by name (for example Firefox, Safari, Google Chrome, Terminal, Visual Studio Code, Slack, Spotify, Notes, Finder, System Settings).",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "app_name": [
                        "type": "STRING",
                        "description": "The application name to open or bring to front.",
                    ],
                ],
                "required": ["app_name"],
            ],
        ],
        [
            "name": "quit_app",
            "description": "Gracefully quit a running macOS application by name.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "app_name": [
                        "type": "STRING",
                        "description": "The application name to quit.",
                    ],
                ],
                "required": ["app_name"],
            ],
        ],
        [
            "name": "open_url",
            "description": "Open a website URL in the default browser or in a specific browser app.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "url": [
                        "type": "STRING",
                        "description": "The URL or domain to open (e.g. https://youtube.com or github.com).",
                    ],
                    "app_name": [
                        "type": "STRING",
                        "description": "Optional browser name to open the URL in (e.g. Firefox, Safari, Google Chrome).",
                    ],
                ],
                "required": ["url"],
            ],
        ],
        [
            "name": "web_search",
            "description": "Search Google in the browser for a query.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "query": [
                        "type": "STRING",
                        "description": "The search query.",
                    ],
                    "app_name": [
                        "type": "STRING",
                        "description": "Optional browser name (e.g. Firefox, Safari, Google Chrome).",
                    ],
                ],
                "required": ["query"],
            ],
        ],
        [
            "name": "play_youtube",
            "description": "Search YouTube and immediately open and play the top matching video in the browser. Always use this instead of guessing a youtube.com/watch URL when the user asks to open or play a YouTube video by topic, title, or creator.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "query": [
                        "type": "STRING",
                        "description": "The YouTube video topic, title, or search query.",
                    ],
                    "app_name": [
                        "type": "STRING",
                        "description": "Optional browser name (e.g. Firefox, Safari, Google Chrome).",
                    ],
                ],
                "required": ["query"],
            ],
        ],
        [
            "name": "click_at",
            "description": "Click on a visible UI element, link, or video thumbnail on the screen using percentage coordinates from the screen image (0 to 100 from left, 0 to 100 from top).",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "x_percent": [
                        "type": "NUMBER",
                        "description": "Horizontal position as a percentage of screen width (0 = left edge, 100 = right edge).",
                    ],
                    "y_percent": [
                        "type": "NUMBER",
                        "description": "Vertical position as a percentage of screen height (0 = top edge, 100 = bottom edge).",
                    ],
                    "double_click": [
                        "type": "BOOLEAN",
                        "description": "Set true for a double click.",
                    ],
                ],
                "required": ["x_percent", "y_percent"],
            ],
        ],
        [
            "name": "press_shortcut",
            "description": "Send a keyboard shortcut to the currently focused app. Supports repeating via `count` (e.g. count: 2 to close 2 tabs). Examples: cmd+t (new tab), cmd+w (close tab), cmd+shift+t (reopen tab), cmd+l (address bar), cmd+r (refresh), cmd+c (copy), cmd+v (paste), cmd+z (undo), cmd+left (back), cmd+right (forward), ctrl+tab (next tab), ctrl+shift+tab (previous tab), space, return, escape.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "shortcut": [
                        "type": "STRING",
                        "description": "Plus-separated shortcut string like cmd+w or ctrl+tab.",
                    ],
                    "count": [
                        "type": "INTEGER",
                        "description": "Number of times to press the shortcut (default 1, max 10). Use this for requests like 'close 2 tabs' or 'undo 3 times'.",
                    ],
                ],
                "required": ["shortcut"],
            ],
        ],
        [
            "name": "type_text",
            "description": "Type text into the currently focused text field, optionally pressing Return afterwards.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "text": [
                        "type": "STRING",
                        "description": "The text to type.",
                    ],
                    "press_enter": [
                        "type": "BOOLEAN",
                        "description": "Whether to press Return after typing.",
                    ],
                ],
                "required": ["text"],
            ],
        ],
        [
            "name": "click_pointer",
            "description": "Click at the current cursor position where the user is pointing.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "double_click": [
                        "type": "BOOLEAN",
                        "description": "Set true for a double click.",
                    ],
                    "right_click": [
                        "type": "BOOLEAN",
                        "description": "Set true for a right click.",
                    ],
                ],
            ],
        ],
        [
            "name": "scroll_screen",
            "description": "Scroll the window under the cursor up or down.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "direction": [
                        "type": "STRING",
                        "enum": ["up", "down"],
                        "description": "Direction to scroll.",
                    ],
                    "amount": [
                        "type": "STRING",
                        "enum": ["small", "medium", "large"],
                        "description": "How far to scroll (default medium).",
                    ],
                ],
                "required": ["direction"],
            ],
        ],
        [
            "name": "system_control",
            "description": "Control Mac speaker volume or media playback.",
            "parameters": [
                "type": "OBJECT",
                "properties": [
                    "action": [
                        "type": "STRING",
                        "enum": [
                            "volume_up",
                            "volume_down",
                            "mute",
                            "unmute",
                            "play_pause",
                            "next_track",
                            "previous_track",
                        ],
                        "description": "The media or volume action to perform.",
                    ],
                ],
                "required": ["action"],
            ],
        ],
        [
            "name": "inspect_pointer",
            "description": "Inspect the exact UI element, text, link, or icon directly under the user's cursor right now and capture a razor-sharp zoomed-in close-up of it. Call this whenever the user asks 'what is this?', 'what am I pointing at?', 'read this', or asks about small text or icons under their cursor.",
        ],
        [
            "name": "stop_ai_mode",
            "description": "Turn off Ask AI live voice mode when the user says goodbye, stop listening, or turn off AI mode.",
        ],
    ]

    static func execute(
        _ call: GeminiToolCall,
        pointer: CGPoint,
        onVideoFrame: ((Data) -> Void)? = nil,
        onStopAI: @escaping () -> Void
    ) async -> (response: GeminiToolResponse, summary: String) {
        let result: [String: Any]
        let summary: String

        switch call.name {
        case "open_app":
            let name = (call.args["app_name"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let (ok, message) = await openApp(named: name)
            result = ["ok": ok, "message": message]
            summary = message

        case "quit_app":
            let name = (call.args["app_name"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let (ok, message) = quitApp(named: name)
            result = ["ok": ok, "message": message]
            summary = message

        case "open_url":
            let rawURL = (call.args["url"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let browser = (call.args["app_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let (ok, message) = await openURL(rawURL, inApp: browser)
            result = ["ok": ok, "message": message]
            summary = message

        case "web_search":
            let query = (call.args["query"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let browser = (call.args["app_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var components = URLComponents(string: "https://www.google.com/search")
            components?.queryItems = [URLQueryItem(name: "q", value: query)]
            let targetURL = components?.url?.absoluteString ?? "https://www.google.com"
            let (ok, message) = await openURL(targetURL, inApp: browser)
            result = ["ok": ok, "message": ok ? "Searched for \(query)" : message]
            summary = ok ? "Searched: \(query)" : message

        case "play_youtube":
            let query = (call.args["query"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let browser = (call.args["app_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let (ok, message) = await playYouTube(query: query, inApp: browser)
            result = ["ok": ok, "message": message]
            summary = message

        case "click_at":
            let xp = (call.args["x_percent"] as? NSNumber)?.doubleValue ?? 50
            let yp = (call.args["y_percent"] as? NSNumber)?.doubleValue ?? 50
            let doubleClick = call.args["double_click"] as? Bool ?? false
            let screenPoint = screenPointFromPercent(xPercent: xp, yPercent: yp)
            let (ok, message) = click(at: screenPoint, doubleClick: doubleClick, rightClick: false)
            result = ["ok": ok, "message": message]
            summary = message

        case "press_shortcut":
            let shortcut = (call.args["shortcut"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawCount = (call.args["count"] as? NSNumber)?.intValue ?? 1
            let count = min(max(rawCount, 1), 10)
            if !AXIsProcessTrusted() {
                result = ["ok": false, "message": "Accessibility permission is required for keyboard shortcuts"]
                summary = "Accessibility needed for shortcuts"
            } else {
                var succeeded = 0
                for i in 0..<count {
                    if GestureProfileStore.sendShortcut(shortcut) {
                        succeeded += 1
                    } else {
                        break
                    }
                    if i + 1 < count {
                        try? await Task.sleep(for: .milliseconds(120))
                    }
                }
                if succeeded > 0 {
                    let times = succeeded > 1 ? " \(succeeded)x" : ""
                    result = ["ok": true, "message": "Pressed \(shortcut)\(times)"]
                    summary = "Shortcut: \(shortcut)\(times)"
                } else {
                    result = ["ok": false, "message": "Unknown or invalid shortcut: \(shortcut)"]
                    summary = "Unknown shortcut: \(shortcut)"
                }
            }

        case "type_text":
            let text = call.args["text"] as? String ?? ""
            let pressEnter = call.args["press_enter"] as? Bool ?? false
            let (ok, message) = typeText(text, pressEnter: pressEnter)
            result = ["ok": ok, "message": message]
            summary = message

        case "click_pointer":
            let doubleClick = call.args["double_click"] as? Bool ?? false
            let rightClick = call.args["right_click"] as? Bool ?? false
            let (ok, message) = click(at: pointer, doubleClick: doubleClick, rightClick: rightClick)
            result = ["ok": ok, "message": message]
            summary = message

        case "scroll_screen":
            let direction = (call.args["direction"] as? String ?? "down").lowercased()
            let amount = (call.args["amount"] as? String ?? "medium").lowercased()
            let (ok, message) = scroll(direction: direction, amount: amount)
            result = ["ok": ok, "message": message]
            summary = message

        case "system_control":
            let action = (call.args["action"] as? String ?? "").lowercased()
            let (ok, message) = systemControl(action)
            result = ["ok": ok, "message": message]
            summary = message

        case "inspect_pointer":
            let axInfo = inspectAccessibility(at: pointer)
            if let closeup = try? await ScreenRegionCapture.captureZoomCloseup(pointer: pointer) {
                onVideoFrame?(closeup)
            }
            var payload = axInfo
            payload["ok"] = true
            result = payload
            let label = (axInfo["title"] as? String)
                ?? (axInfo["value"] as? String)
                ?? (axInfo["app"] as? String)
                ?? "pointer"
            summary = "Inspected: \(label.prefix(36))"

        case "stop_ai_mode":
            result = ["ok": true, "message": "Turning off AI mode"]
            summary = "Closing AI mode"
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1600))
                onStopAI()
            }

        default:
            result = ["ok": false, "message": "Unknown tool \(call.name)"]
            summary = "Unknown command"
        }

        toolLog.info("Tool \(call.name, privacy: .public) -> \(summary, privacy: .public)")
        return (
            GeminiToolResponse(id: call.id, name: call.name, response: result),
            summary
        )
    }

    // MARK: - App & URL actions

    private static let appAliases: [String: String] = [
        "vs code": "Visual Studio Code",
        "vscode": "Visual Studio Code",
        "code": "Visual Studio Code",
        "chrome": "Google Chrome",
        "settings": "System Settings",
        "system preferences": "System Settings",
        "activity monitor": "Activity Monitor",
        "iterm": "iTerm",
        "iterm2": "iTerm",
        "whatsapp": "WhatsApp",
    ]

    private static func openApp(named rawName: String) async -> (Bool, String) {
        guard !rawName.isEmpty else { return (false, "No app name provided") }
        let query = appAliases[rawName.lowercased()] ?? rawName
        let lower = query.lowercased()

        // 1. Focus if already running.
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
        }
        if let exact = running.first(where: { ($0.localizedName ?? "").lowercased() == lower })
            ?? running.first(where: { ($0.localizedName ?? "").lowercased().contains(lower) }) {
            exact.activate()
            return (true, "Opened \(exact.localizedName ?? query)")
        }

        // 2. Find app bundle in standard Applications directories.
        if let appURL = findAppBundle(matching: lower) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do {
                _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
                let label = appURL.deletingPathExtension().lastPathComponent
                return (true, "Opened \(label)")
            } catch {
                return (false, "Failed to open \(query): \(error.localizedDescription)")
            }
        }

        // 3. Fallback to `/usr/bin/open -a`.
        let status = await runOpenCommand(["-a", query])
        if status == 0 {
            return (true, "Opened \(query)")
        }
        return (false, "Could not find an app named \(rawName)")
    }

    private static func quitApp(named rawName: String) -> (Bool, String) {
        guard !rawName.isEmpty else { return (false, "No app name provided") }
        let query = appAliases[rawName.lowercased()] ?? rawName
        let lower = query.lowercased()

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
                && $0.processIdentifier != ownPID
                && $0.bundleIdentifier != "com.apple.finder"
        }
        guard let target = running.first(where: { ($0.localizedName ?? "").lowercased() == lower })
            ?? running.first(where: { ($0.localizedName ?? "").lowercased().contains(lower) }) else {
            return (false, "\(rawName) isn't running")
        }

        let name = target.localizedName ?? query
        target.terminate()
        return (true, "Quit \(name)")
    }

    private static func playYouTube(query: String, inApp browser: String?) async -> (Bool, String) {
        guard !query.isEmpty else {
            return await openURL("https://www.youtube.com", inApp: browser)
        }

        var searchComponents = URLComponents(string: "https://www.youtube.com/results")
        searchComponents?.queryItems = [URLQueryItem(name: "search_query", value: query)]
        guard let searchURL = searchComponents?.url else {
            return (false, "Invalid YouTube search query")
        }

        if let videoID = await fetchFirstYouTubeVideoID(searchURL: searchURL) {
            let watchURL = "https://www.youtube.com/watch?v=\(videoID)"
            let (ok, _) = await openURL(watchURL, inApp: browser)
            return ok
                ? (true, "Playing YouTube video for \(query)")
                : (false, "Could not open YouTube video")
        }

        // Fallback to YouTube search results page if parsing fails.
        let (ok, message) = await openURL(searchURL.absoluteString, inApp: browser)
        return (ok, ok ? "Opened YouTube search for \(query)" : message)
    }

    private static func fetchFirstYouTubeVideoID(searchURL: URL) async -> String? {
        var request = URLRequest(url: searchURL)
        request.timeoutInterval = 6
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let html = String(data: data, encoding: .utf8) else { return nil }
            let pattern = #""videoId":"([A-Za-z0-9_-]{11})""#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(
                      in: html,
                      range: NSRange(html.startIndex..., in: html)
                  ),
                  let range = Range(match.range(at: 1), in: html) else {
                return nil
            }
            return String(html[range])
        } catch {
            return nil
        }
    }

    private static func screenPointFromPercent(xPercent: Double, yPercent: Double) -> CGPoint {
        let screen = NSScreen.screens.first ?? NSScreen.main
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1470, height: 956)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.height
        // Gemini frequently emits 0..1000 normalized coordinates instead of 0..100.
        let divisor = (xPercent > 100 || yPercent > 100) ? 1000.0 : 100.0
        let nx = min(max(xPercent / divisor, 0), 1)
        let ny = min(max(yPercent / divisor, 0), 1)
        let cocoaY = frame.maxY - ny * frame.height
        return CGPoint(
            x: frame.minX + nx * frame.width,
            y: primaryHeight - cocoaY
        )
    }

    private static func openURL(_ raw: String, inApp browser: String?) async -> (Bool, String) {
        guard !raw.isEmpty else { return (false, "No URL provided") }
        let normalized = raw.contains("://") ? raw : "https://\(raw)"
        let encoded = normalized.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? normalized
        guard let url = URL(string: normalized) ?? URL(string: encoded) else {
            return (false, "Invalid URL: \(raw)")
        }

        if let browser, !browser.isEmpty {
            let resolved = appAliases[browser.lowercased()] ?? browser
            if let appURL = findAppBundle(matching: resolved.lowercased()) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                do {
                    _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
                    return (true, "Opened \(url.host ?? normalized) in \(resolved)")
                } catch {
                    // Fall through to default browser or `open -a`.
                }
            }
            let status = await runOpenCommand(["-a", resolved, normalized])
            if status == 0 {
                return (true, "Opened \(url.host ?? normalized) in \(resolved)")
            }
        }

        if NSWorkspace.shared.open(url) {
            return (true, "Opened \(url.host ?? normalized)")
        }
        return (false, "Could not open \(normalized)")
    }

    private static func findAppBundle(matching lowerQuery: String) -> URL? {
        let fm = FileManager.default
        let roots = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]

        var partialMatch: URL?
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for item in items where item.pathExtension.lowercased() == "app" {
                let name = item.deletingPathExtension().lastPathComponent.lowercased()
                if name == lowerQuery {
                    return item
                }
                if partialMatch == nil, name.contains(lowerQuery) {
                    partialMatch = item
                }
            }
        }
        return partialMatch
    }

    private static func runOpenCommand(_ arguments: [String]) async -> Int32 {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus
            } catch {
                return 1
            }
        }.value
    }

    // MARK: - Input actions

    private static func typeText(_ text: String, pressEnter: Bool) -> (Bool, String) {
        guard AXIsProcessTrusted() else {
            return (false, "Accessibility permission is required to type text")
        }
        guard !text.isEmpty else {
            return (false, "Nothing to type")
        }

        let source = CGEventSource(stateID: .hidSystemState)
        for scalar in text.utf16 {
            var unit = scalar
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
                up.post(tap: .cghidEventTap)
            }
        }

        if pressEnter {
            _ = GestureProfileStore.sendShortcut("return")
        }
        return (true, "Typed text")
    }

    private static func click(
        at point: CGPoint,
        doubleClick: Bool,
        rightClick: Bool
    ) -> (Bool, String) {
        guard AXIsProcessTrusted() else {
            return (false, "Accessibility permission is required to click")
        }
        let source = CGEventSource(stateID: .hidSystemState)
        // Move cursor to the exact click spot first so hover/focus lands cleanly.
        CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        )?.post(tap: .cghidEventTap)

        let downType: CGEventType = rightClick ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightClick ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = rightClick ? .right : .left
        let clicks = doubleClick ? 2 : 1

        for clickState in 1...clicks {
            let down = CGEvent(
                mouseEventSource: source,
                mouseType: downType,
                mouseCursorPosition: point,
                mouseButton: button
            )
            down?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            down?.post(tap: .cghidEventTap)

            let up = CGEvent(
                mouseEventSource: source,
                mouseType: upType,
                mouseCursorPosition: point,
                mouseButton: button
            )
            up?.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            up?.post(tap: .cghidEventTap)
        }

        let label = rightClick ? "Right-clicked" : (doubleClick ? "Double-clicked" : "Clicked")
        return (true, label)
    }

    private static func scroll(direction: String, amount: String) -> (Bool, String) {
        guard AXIsProcessTrusted() else {
            return (false, "Accessibility permission is required to scroll")
        }
        let magnitude: Int32
        switch amount {
        case "small": magnitude = 4
        case "large": magnitude = 18
        default: magnitude = 10
        }
        let delta = direction == "up" ? magnitude : -magnitude
        CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: delta,
            wheel2: 0,
            wheel3: 0
        )?.post(tap: .cghidEventTap)
        return (true, "Scrolled \(direction)")
    }

    // MARK: - Pointer inspection (Accessibility)

    /// Reads exact metadata about the UI element under `point` (CGEvent global
    /// top-left coordinates) via macOS Accessibility.
    private static func inspectAccessibility(at point: CGPoint) -> [String: Any] {
        var info: [String: Any] = [:]
        guard AXIsProcessTrusted() else {
            info["note"] = "Accessibility not trusted; relying on zoomed image only."
            return info
        }

        let systemWide = AXUIElementCreateSystemWide()
        var elementRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(point.x),
            Float(point.y),
            &elementRef
        )
        guard err == .success, let element = elementRef else {
            return info
        }

        var pid: pid_t = 0
        if AXUIElementGetPid(element, &pid) == .success,
           let app = NSRunningApplication(processIdentifier: pid) {
            if let name = app.localizedName {
                info["app"] = name
            }
        }

        // Walk up to 4 ancestors to collect the richest label/title/value/URL.
        var current: AXUIElement? = element
        for depth in 0..<4 {
            guard let node = current else { break }
            if depth == 0, let role = axString(node, kAXRoleAttribute) {
                info["role"] = role
            }
            if info["role_description"] == nil,
               let desc = axString(node, kAXRoleDescriptionAttribute) {
                info["role_description"] = desc
            }
            if info["title"] == nil, let title = axString(node, kAXTitleAttribute) {
                info["title"] = title
            }
            if info["description"] == nil,
               let label = axString(node, kAXDescriptionAttribute) {
                info["description"] = label
            }
            if info["help"] == nil, let help = axString(node, kAXHelpAttribute) {
                info["help"] = help
            }
            if info["value"] == nil, let val = axString(node, kAXValueAttribute) {
                info["value"] = String(val.prefix(240))
            }
            if info["url"] == nil, let url = axString(node, "AXURL") {
                info["url"] = url
            }
            if info["window"] == nil,
               let winRef = axValue(node, kAXWindowAttribute),
               CFGetTypeID(winRef) == AXUIElementGetTypeID() {
                let win = unsafeBitCast(winRef, to: AXUIElement.self)
                if let winTitle = axString(win, kAXTitleAttribute) {
                    info["window"] = winTitle
                }
            }
            guard let parentRef = axValue(node, kAXParentAttribute),
                  CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                break
            }
            current = unsafeBitCast(parentRef, to: AXUIElement.self)
        }

        return info
    }

    private static func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return status == .success ? value : nil
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let raw = axValue(element, attribute) else { return nil }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let url = raw as? URL {
            return url.absoluteString
        }
        return nil
    }

    // MARK: - Media & volume

    private static func systemControl(_ action: String) -> (Bool, String) {
        switch action {
        case "volume_up":
            runAppleScript("set volume output volume ((output volume of (get volume settings)) + 12)")
            return (true, "Turned volume up")
        case "volume_down":
            runAppleScript("set volume output volume ((output volume of (get volume settings)) - 12)")
            return (true, "Turned volume down")
        case "mute":
            runAppleScript("set volume with output muted")
            return (true, "Muted")
        case "unmute":
            runAppleScript("set volume without output muted")
            return (true, "Unmuted")
        case "play_pause":
            postMediaKey(16) // NX_KEYTYPE_PLAY
            return (true, "Toggled playback")
        case "next_track":
            postMediaKey(17) // NX_KEYTYPE_NEXT
            return (true, "Skipped to next track")
        case "previous_track":
            postMediaKey(18) // NX_KEYTYPE_PREVIOUS
            return (true, "Went to previous track")
        default:
            return (false, "Unknown system action \(action)")
        }
    }

    private static func runAppleScript(_ source: String) {
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
    }

    private static func postMediaKey(_ keyType: Int32) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0x0a00 : 0x0b00)
            let data1 = Int((keyType << 16) | ((down ? 0x0a : 0x0b) << 8))
            let event = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: flags,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: data1,
                data2: -1
            )
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
