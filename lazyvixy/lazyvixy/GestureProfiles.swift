//
//  GestureProfiles.swift
//  lazyvixy
//
//  Per-app and per-site gesture profiles, backed by gestures.json.
//

import AppKit
import ApplicationServices
import Combine
import Foundation
import Quartz

/// The application and optional browser location against which a gesture is resolved.
nonisolated public struct GestureTarget: Equatable, Sendable {
    public let pid: pid_t
    public let app: String
    public let bundleID: String?
    public let url: String?

    public init(pid: pid_t, app: String, bundleID: String? = nil, url: String? = nil) {
        self.pid = pid
        self.app = app
        self.bundleID = bundleID
        self.url = url
    }
}

@MainActor
public final class GestureTargetResolver {
    private var lastExternalTarget: GestureTarget?

    public init() {}

    public func current() -> GestureTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.processIdentifier == getpid() {
            return lastExternalTarget
        }

        let target = GestureTarget(
            pid: app.processIdentifier,
            app: app.localizedName ?? "Unknown app",
            bundleID: app.bundleIdentifier,
            url: lastExternalTarget?.pid == app.processIdentifier
                ? lastExternalTarget?.url
                : nil
        )
        lastExternalTarget = target
        return target
    }
}

/// A named action or custom keyboard shortcut assigned by the user.
nonisolated public enum GestureActionSpec: Equatable, Sendable {
    case named(String)
    case keys([String])

    public static let actionShortcuts: [String: [String]] = [
        "previous_tab": ["ctrl", "shift", "tab"],
        "prev_tab": ["ctrl", "shift", "tab"],
        "left_tab": ["ctrl", "shift", "tab"],
        "tab_left": ["ctrl", "shift", "tab"],
        "next_tab": ["ctrl", "tab"],
        "right_tab": ["ctrl", "tab"],
        "tab_right": ["ctrl", "tab"],
        "new_tab": ["cmd", "t"],
        "close_tab": ["cmd", "w"],
        "reopen_tab": ["cmd", "shift", "t"],
        "go_back": ["cmd", "["],
        "back": ["cmd", "["],
        "go_forward": ["cmd", "]"],
        "forward": ["cmd", "]"],
        "reload": ["cmd", "r"],
        "refresh": ["cmd", "r"],
        "address_bar": ["cmd", "l"],
        "find": ["cmd", "f"],
        "copy": ["cmd", "c"],
        "paste": ["cmd", "v"],
        "cut": ["cmd", "x"],
        "undo": ["cmd", "z"],
        "redo": ["cmd", "shift", "z"],
        "select_all": ["cmd", "a"],
        "save": ["cmd", "s"],
        "arrow_down": ["down"],
        "arrow_up": ["up"],
        "space": ["space"],
    ]

    public static let modifierNames: Set<String> = [
        "cmd", "command", "shift", "ctrl", "control", "opt", "option", "alt",
    ]

    public static let keyNames: Set<String> = [
        "a", "s", "d", "f", "h", "g", "z", "x", "c", "v", "b", "q", "w",
        "e", "r", "y", "t", "1", "2", "3", "4", "6", "5", "=", "9", "7",
        "-", "8", "0", "]", "o", "u", "[", "i", "p", "return", "enter", "l",
        "j", "'", "k", ";", "\\", ",", "/", "n", "m", ".", "tab", "space",
        "`", "delete", "backspace", "escape", "esc", "left", "right", "down",
        "up", "home", "end", "pageup", "pagedown", "forwarddelete",
    ]

    /// Parses a string, key array, `{keys: [...]}`, or `{keys: "cmd+..."}` value.
    public init?(jsonValue: Any) {
        if let string = jsonValue as? String {
            if Self.actionShortcuts[string] != nil {
                self = .named(string)
                return
            }
            if string.contains("+") {
                let keys = Self.splitKeyString(string)
                guard !keys.isEmpty else { return nil }
                self = .keys(keys)
                return
            }
            if Self.keyNames.contains(string.lowercased()) {
                self = .keys([string.lowercased()])
                return
            }
            return nil
        }

        if let array = jsonValue as? [Any] {
            let keys = array.compactMap(Self.keyName)
            guard keys.count == array.count, !keys.isEmpty else { return nil }
            self = .keys(keys)
            return
        }

        if let dictionary = jsonValue as? [String: Any], let rawKeys = dictionary["keys"] {
            if let string = rawKeys as? String {
                let keys = Self.splitKeyString(string)
                guard !keys.isEmpty else { return nil }
                self = .keys(keys)
                return
            }
            if let array = rawKeys as? [Any] {
                let keys = array.compactMap(Self.keyName)
                guard keys.count == array.count, !keys.isEmpty else { return nil }
                self = .keys(keys)
                return
            }
        }

        return nil
    }

    public var shortcutKeys: [String]? {
        switch self {
        case .named(let name):
            return Self.actionShortcuts[name]
        case .keys(let keys):
            return keys
        }
    }

    /// The stable representation written to gestures.json.
    public var jsonValue: Any {
        switch self {
        case .named(let name):
            return name
        case .keys(let keys):
            return ["keys": keys]
        }
    }

    public var displayName: String {
        switch self {
        case .named(let name):
            return name.replacingOccurrences(of: "_", with: " ")
        case .keys(let keys):
            return keys.joined(separator: "+")
        }
    }

    public var hasValidShortcut: Bool {
        guard let keys = shortcutKeys, !keys.isEmpty else { return false }
        let nonModifiers = keys.filter { !Self.modifierNames.contains($0) }
        return !nonModifiers.isEmpty && keys.allSatisfy {
            Self.modifierNames.contains($0) || Self.keyNames.contains($0)
        }
    }

    private static func splitKeyString(_ string: String) -> [String] {
        string.split(separator: "+", omittingEmptySubsequences: true).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }.filter { !$0.isEmpty }
    }

    private static func keyName(_ value: Any) -> String? {
        if let string = value as? String {
            return string.lowercased()
        }
        if let number = value as? NSNumber {
            return number.stringValue.lowercased()
        }
        return nil
    }
}

public enum GestureMappingScope: String, CaseIterable, Identifiable, Sendable {
    case `default`
    case app
    case site

    public var id: String { rawValue }
}

public enum GestureProfileStoreError: LocalizedError {
    case invalidConfiguration
    case invalidShortcut
    case missingApplicationKey
    case missingWebsite

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            return "gestures.json does not contain a JSON object."
        case .invalidShortcut:
            return "Choose a named action or enter a valid keyboard shortcut."
        case .missingApplicationKey:
            return "The target application has neither a bundle identifier nor a name."
        case .missingWebsite:
            return "No website is available for this app. Use an app or default mapping instead."
        }
    }
}

/// Loads, edits, and resolves manual profiles. The store is MainActor because
/// shortcut execution activates NSRunningApplication. File reloads are small
/// and happen only after a modification change.
@MainActor
public final class GestureProfileStore: ObservableObject {
    public let path: URL
    @Published public private(set) var revision = 0
    public private(set) var lastError: String?

    private var rawConfig: [String: Any] = [
        "default": [:],
        "apps": [:],
        "sites": [:],
    ]
    private var defaultMappings: [String: GestureActionSpec] = [:]
    private var appMappings: [String: [String: GestureActionSpec]] = [:]
    private var siteMappings: [String: [String: GestureActionSpec]] = [:]
    private var fingerprint: FileFingerprint?

    /// Uses ~/Library/Application Support/lazyvixy/gestures.json by default.
    /// An existing file is untouched. On first launch, a bundled gestures.json is
    /// copied there; otherwise a small built-in default profile is seeded.
    public init(path: URL? = nil, bundle: Bundle = .main) {
        if let path {
            self.path = path
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.path = support
                .appendingPathComponent("lazyvixy", isDirectory: true)
                .appendingPathComponent("gestures.json", conformingTo: .json)
        }

        Self.seedIfNeeded(at: self.path, bundle: bundle)
        reload()
    }

    /// Reloads immediately when the file changed. Invalid JSON leaves the last
    /// usable profile active and exposes the problem through `lastError`.
    public func reloadIfNeeded() {
        guard Self.fileFingerprint(at: path) != fingerprint else { return }
        reload()
    }

    public func reload() {
        let currentFingerprint = Self.fileFingerprint(at: path)
        do {
            let data = try Data(contentsOf: path)
            let object = try JSONSerialization.jsonObject(with: data)
            guard let dictionary = object as? [String: Any] else {
                throw GestureProfileStoreError.invalidConfiguration
            }
            install(dictionary)
            fingerprint = currentFingerprint
            lastError = nil
        } catch {
            // Match the Python loader: do not repeatedly parse the same bad file.
            fingerprint = currentFingerprint
            lastError = "Invalid \(path.path): \(error.localizedDescription)"
        }
        revision += 1
    }

    /// Resolution precedence is default < bundle/app name < most-specific site.
    public func resolve(_ gesture: String, target: GestureTarget) -> GestureActionSpec? {
        resolve(
            gesture,
            appName: target.app,
            bundleID: target.bundleID,
            url: target.url
        )
    }

    public func resolve(
        _ gesture: String,
        appName: String,
        bundleID: String? = nil,
        url: String? = nil
    ) -> GestureActionSpec? {
        reloadIfNeeded()
        var mapping = defaultMappings

        for key in [bundleID, appName] {
            guard let key, !key.isEmpty else { continue }
            if let exact = appMappings[key] {
                mapping.merge(exact) { _, new in new }
            } else if let folded = appMappings.first(where: {
                $0.key.gpCasefold == key.gpCasefold
            })?.value {
                mapping.merge(folded) { _, new in new }
            }
        }

        if let site = matchingSite(url) {
            mapping.merge(site) { _, new in new }
        }
        return mapping[gesture]
    }

    /// Returns only the mapping declared in one scope, without inherited fallbacks.
    public func mapping(
        _ gesture: String,
        scope: GestureMappingScope,
        target: GestureTarget?
    ) -> GestureActionSpec? {
        reloadIfNeeded()
        switch scope {
        case .default:
            return defaultMappings[gesture]
        case .app:
            guard let target else { return nil }
            for key in [target.bundleID, target.app] {
                guard let key else { continue }
                if let exact = appMappings[key]?[gesture] {
                    return exact
                }
                if let folded = appMappings.first(where: {
                    $0.key.gpCasefold == key.gpCasefold
                })?.value[gesture] {
                    return folded
                }
            }
            return nil
        case .site:
            guard let host = Self.urlHost(target?.url) else { return nil }
            return siteMappings.first(where: {
                Self.urlHost($0.key) == host
            })?.value[gesture]
        }
    }

    /// Adds, replaces, or removes a user mapping while preserving unrelated JSON.
    public func setMapping(
        _ gesture: String,
        to spec: GestureActionSpec?,
        scope: GestureMappingScope,
        target: GestureTarget? = nil
    ) throws {
        if let spec, !spec.hasValidShortcut {
            throw GestureProfileStoreError.invalidShortcut
        }

        var config = try readConfigForWriting()
        let sectionName: String
        let mappingKey: String?
        switch scope {
        case .default:
            sectionName = "default"
            mappingKey = nil
        case .app:
            sectionName = "apps"
            mappingKey = target?.bundleID ?? target?.app
            guard mappingKey?.isEmpty == false else {
                throw GestureProfileStoreError.missingApplicationKey
            }
        case .site:
            sectionName = "sites"
            mappingKey = Self.urlHost(target?.url)
            guard mappingKey != nil else {
                throw GestureProfileStoreError.missingWebsite
            }
        }

        if let mappingKey {
            var section = config[sectionName] as? [String: Any] ?? [:]
            if spec == nil, scope == .app {
                let targetKeys = [target?.bundleID, target?.app]
                    .compactMap { $0?.gpCasefold }
                for key in section.keys where targetKeys.contains(key.gpCasefold) {
                    var mappings = section[key] as? [String: Any] ?? [:]
                    mappings.removeValue(forKey: gesture)
                    section[key] = mappings
                }
            } else if spec == nil, scope == .site {
                for key in section.keys where Self.urlHost(key) == mappingKey {
                    var mappings = section[key] as? [String: Any] ?? [:]
                    mappings.removeValue(forKey: gesture)
                    section[key] = mappings
                }
            } else {
                var mappings = section[mappingKey] as? [String: Any] ?? [:]
                if let spec {
                    mappings[gesture] = spec.jsonValue
                } else {
                    mappings.removeValue(forKey: gesture)
                }
                section[mappingKey] = mappings
            }
            config[sectionName] = section
        } else {
            var mappings = config[sectionName] as? [String: Any] ?? [:]
            if let spec {
                mappings[gesture] = spec.jsonValue
            } else {
                mappings.removeValue(forKey: gesture)
            }
            config[sectionName] = mappings
        }

        try writeConfig(config)
        install(config)
        fingerprint = Self.fileFingerprint(at: path)
        lastError = nil
        revision += 1
    }

    /// Activates the target and posts the complete shortcut through CGEvent.
    /// Returns the same success/description pair as the Python implementation.
    public func execute(
        _ spec: GestureActionSpec,
        target: GestureTarget
    ) -> (success: Bool, message: String) {
        guard let keys = spec.shortcutKeys else {
            return (false, "unknown action")
        }
        guard spec.hasValidShortcut else {
            return (false, "unknown key")
        }
        guard let app = NSRunningApplication(processIdentifier: target.pid) else {
            return (false, "app not running")
        }

        app.activate()
        Thread.sleep(forTimeInterval: 0.08)
        guard Self.sendKeys(keys) else {
            return (false, "shortcut failed")
        }
        return (true, spec.displayName)
    }

    /// Sends a keyboard shortcut string (e.g. "cmd+t", "space", "new_tab")
    /// directly to whichever app is currently focused.
    public static func sendShortcut(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        let spec: GestureActionSpec
        if let parsed = GestureActionSpec(jsonValue: trimmed) {
            spec = parsed
        } else if GestureActionSpec.keyNames.contains(trimmed) {
            spec = .keys([trimmed])
        } else {
            return false
        }
        guard let keys = spec.shortcutKeys, spec.hasValidShortcut else {
            return false
        }
        return sendKeys(keys)
    }

    public func execute(
        _ gesture: String,
        target: GestureTarget
    ) -> (success: Bool, message: String) {
        guard let spec = resolve(gesture, target: target) else {
            return (false, "unknown action")
        }
        return execute(spec, target: target)
    }

    /// Normalizes a URL or site key to a lowercase hostname without a trailing dot.
    public nonisolated static func urlHost(_ rawURL: String?) -> String? {
        guard var rawURL = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty else { return nil }
        if !rawURL.contains("://") {
            rawURL = "https://" + rawURL
        }
        guard let host = URLComponents(string: rawURL)?.host else { return nil }
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return normalized.isEmpty ? nil : normalized
    }

    /// Finds the active website URL in the focused window. Supports `URL` and
    /// `String` values for `AXURL`, window `AXDocument`, and browser address
    /// bar `AXTextField` values (needed for Firefox / Chromium variants).
    /// Nonisolated so callers can keep Accessibility traversal off main.
    public nonisolated static func focusedURL(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        var window = GPAX.element(app, attribute: kAXFocusedWindowAttribute as CFString)
        if window == nil {
            window = GPAX.children(app, attribute: kAXWindowsAttribute as CFString).first
        }
        guard let window else { return nil }

        // Some browsers expose the current page URL directly as AXDocument.
        if let doc = urlString(GPAX.attribute(window, kAXDocumentAttribute as CFString)),
           doc.hasPrefix("http://") || doc.hasPrefix("https://") {
            return doc
        }

        var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var visited = 0
        var addressBarCandidate: String?

        while !queue.isEmpty && visited < 600 {
            let (element, depth) = queue.removeFirst()
            visited += 1
            let role = GPAX.attribute(element, kAXRoleAttribute as CFString) as? String ?? ""

            if role == "AXWebArea",
               let url = urlString(GPAX.attribute(element, kAXURLAttribute as CFString)),
               url.hasPrefix("http://") || url.hasPrefix("https://") {
                return url
            }

            if addressBarCandidate == nil,
               role == "AXTextField" || role == "AXComboBox",
               let value = GPAX.attribute(element, kAXValueAttribute as CFString) as? String,
               looksLikeWebAddress(value) {
                addressBarCandidate = value
            }

            guard depth < 14 else { continue }
            for child in GPAX.children(element) {
                queue.append((child, depth + 1))
            }
        }

        return addressBarCandidate
    }

    private nonisolated static func urlString(_ raw: AnyObject?) -> String? {
        if let url = raw as? URL {
            return url.absoluteString
        }
        if let string = raw as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private nonisolated static func looksLikeWebAddress(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return false }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return urlHost(trimmed) != nil
        }
        return trimmed.contains(".") && urlHost(trimmed) != nil
    }

    private func install(_ config: [String: Any]) {
        rawConfig = config
        defaultMappings = Self.parseMapping(config["default"])
        appMappings = Self.parseSections(config["apps"])
        siteMappings = Self.parseSections(config["sites"])
    }

    private func matchingSite(_ url: String?) -> [String: GestureActionSpec]? {
        guard let host = Self.urlHost(url) else { return nil }
        var bestHost: String?
        var bestMapping: [String: GestureActionSpec]?
        for (rawKey, mapping) in siteMappings {
            guard let key = Self.urlHost(rawKey),
                  host == key || host.hasSuffix("." + key) else { continue }
            if bestHost == nil || key.count > bestHost!.count {
                bestHost = key
                bestMapping = mapping
            }
        }
        return bestMapping
    }

    private func readConfigForWriting() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: path.path) else {
            return ["default": [:], "apps": [:], "sites": [:]]
        }
        let data = try Data(contentsOf: path)
        let object = try JSONSerialization.jsonObject(with: data)
        guard var config = object as? [String: Any] else {
            throw GestureProfileStoreError.invalidConfiguration
        }
        if config["default"] == nil { config["default"] = [:] }
        if config["apps"] == nil { config["apps"] = [:] }
        if config["sites"] == nil { config["sites"] = [:] }
        return config
    }

    private func writeConfig(_ config: [String: Any]) throws {
        let manager = FileManager.default
        let directory = path.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)

        if manager.fileExists(atPath: path.path) {
            let backup = path.appendingPathExtension("bak")
            if manager.fileExists(atPath: backup.path) {
                try manager.removeItem(at: backup)
            }
            try manager.copyItem(at: path, to: backup)
        }

        let data = try JSONSerialization.data(
            withJSONObject: config,
            options: [.prettyPrinted, .sortedKeys]
        ) + Data([0x0A])
        // Data's atomic option writes and renames a sibling temporary file.
        try data.write(to: path, options: .atomic)
    }

    private static func parseMapping(_ value: Any?) -> [String: GestureActionSpec] {
        guard let dictionary = value as? [String: Any] else { return [:] }
        var result: [String: GestureActionSpec] = [:]
        for (gesture, value) in dictionary {
            if let spec = GestureActionSpec(jsonValue: value) {
                result[gesture] = spec
            }
        }
        return result
    }

    private static func parseSections(_ value: Any?) -> [String: [String: GestureActionSpec]] {
        guard let dictionary = value as? [String: Any] else { return [:] }
        var result: [String: [String: GestureActionSpec]] = [:]
        for (key, value) in dictionary where value is [String: Any] {
            result[key] = parseMapping(value)
        }
        return result
    }

    private static func sendKeys(_ keys: [String]) -> Bool {
        var flags: CGEventFlags = []
        var mainKey: String?
        for key in keys {
            if let modifier = modifierFlags[key] {
                flags.insert(modifier)
            } else {
                mainKey = key
            }
        }
        guard let mainKey, let keycode = keycodes[mainKey] else { return false }

        for down in [true, false] {
            guard let event = CGEvent(
                keyboardEventSource: nil,
                virtualKey: keycode,
                keyDown: down
            ) else { return false }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    private static func seedIfNeeded(at path: URL, bundle: Bundle) {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: path.path) else { return }
        do {
            try manager.createDirectory(
                at: path.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if let bundled = bundle.url(forResource: "gestures", withExtension: "json") {
                try manager.copyItem(at: bundled, to: path)
            } else {
                let defaults: [String: Any] = [
                    "default": [:],
                    "apps": [:],
                    "sites": [:],
                ]
                let data = try JSONSerialization.data(
                    withJSONObject: defaults,
                    options: [.prettyPrinted, .sortedKeys]
                ) + Data([0x0A])
                try data.write(to: path, options: .atomic)
            }
        } catch {
            // reload() reports a useful read error; initialization remains usable.
        }
    }

    private static func fileFingerprint(at path: URL) -> FileFingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
              let date = attributes[.modificationDate] as? Date else { return nil }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        return FileFingerprint(modified: date.timeIntervalSince1970, size: size)
    }

    private struct FileFingerprint: Equatable {
        let modified: TimeInterval
        let size: UInt64
    }

    private static let modifierFlags: [String: CGEventFlags] = [
        "cmd": .maskCommand,
        "command": .maskCommand,
        "shift": .maskShift,
        "ctrl": .maskControl,
        "control": .maskControl,
        "opt": .maskAlternate,
        "option": .maskAlternate,
        "alt": .maskAlternate,
    ]

    private static let keycodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
        "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40,
        ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53, "left": 123, "right": 124, "down": 125,
        "up": 126, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "forwarddelete": 117,
    ]
}

nonisolated private extension String {
    var gpCasefold: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }
}

/// File-private Accessibility helpers keep this file independently usable.
nonisolated private enum GPAX {
    static func attribute(_ element: AXUIElement, _ name: CFString) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else {
            return nil
        }
        return value
    }

    static func element(_ element: AXUIElement, attribute name: CFString) -> AXUIElement? {
        guard let value = attribute(element, name),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func children(
        _ element: AXUIElement,
        attribute name: CFString = kAXChildrenAttribute as CFString
    ) -> [AXUIElement] {
        attribute(element, name) as? [AXUIElement] ?? []
    }
}
