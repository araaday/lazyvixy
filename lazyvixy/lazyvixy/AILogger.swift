//
//  AILogger.swift
//  lazyvixy
//

import Foundation

/// Lightweight diagnostic log in the temp folder (never logs API keys or
/// sensitive content) so Live audio/WebSocket issues are easy to inspect.
enum AILogger {
    static let logURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("lazyvixy-ai.log")
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? Data().write(to: logURL)
    }

    static func log(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logURL.path),
           let handle = try? FileHandle(forWritingTo: logURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? FileManager.default.createDirectory(
                at: logURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: logURL)
        }
    }
}
