//
//  ScreenRegionCapture.swift
//  lazyvixy
//

import AppKit
import ScreenCaptureKit

enum ScreenRegionCaptureError: LocalizedError {
    case permissionDenied
    case noDisplay
    case captureFailed(String)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Allow Screen Recording for lazyvixy, then try again"
        case .noDisplay:
            return "No display found"
        case let .captureFailed(message):
            return "Screen capture failed: \(message)"
        case .encodingFailed:
            return "Could not encode the captured frame"
        }
    }
}

enum ScreenRegionCapture {
    /// Triggers the native macOS ScreenCaptureKit permission flow so the app
    /// is registered in Screen & System Audio Recording.
    static func requestAccess() async -> Bool {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
            return true
        } catch {
            _ = CGRequestScreenCaptureAccess()
            return CGPreflightScreenCaptureAccess()
        }
    }

    /// Captures the active display (`1024px` wide) with a red ring at the
    /// exact pointer location AND composites a razor-sharp Retina close-up
    /// loupe of the 300x300 pt area around the cursor in the opposite corner
    /// so small text, icons, and code under the pointer are always crisp.
    static func captureLiveFrame(
        pointer: CGPoint,
        maxWidth: Int = 1024
    ) async throws -> Data {
        let content = try await shareableContent()
        guard let display = display(for: pointer, in: content) else {
            throw ScreenRegionCaptureError.noDisplay
        }

        let bounds = CGDisplayBounds(display.displayID)
        let aspect = bounds.height / max(bounds.width, 1)
        let width = min(maxWidth, max(320, Int(bounds.width)))
        let height = max(200, Int((Double(width) * Double(aspect)).rounded()))

        let filter = makeFilter(display: display, content: content)

        // Full-screen frame for overall context.
        let fullConfig = SCStreamConfiguration()
        fullConfig.sourceRect = CGRect(origin: .zero, size: bounds.size)
        fullConfig.width = width
        fullConfig.height = height
        fullConfig.showsCursor = false
        fullConfig.capturesAudio = false
        fullConfig.queueDepth = 1

        // Crisp Retina close-up crop around the pointer.
        let cropSide: CGFloat = min(300, min(bounds.width, bounds.height))
        let cropRect = clampedCropRect(around: pointer, side: cropSide, in: bounds)
        let loupePixels = 320
        let cropConfig = SCStreamConfiguration()
        cropConfig.sourceRect = cropRect
        cropConfig.width = loupePixels
        cropConfig.height = loupePixels
        cropConfig.showsCursor = false
        cropConfig.capturesAudio = false
        cropConfig.queueDepth = 1

        let fullImage: CGImage
        let cropImage: CGImage?
        do {
            fullImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: fullConfig
            )
            cropImage = try? await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: cropConfig
            )
        } catch {
            throw ScreenRegionCaptureError.captureFailed(error.localizedDescription)
        }

        let fullNormalized = CGPoint(
            x: (pointer.x - bounds.minX) / max(bounds.width, 1),
            y: (pointer.y - bounds.minY) / max(bounds.height, 1)
        )
        let cropNormalized = CGPoint(
            x: ((pointer.x - bounds.minX) - cropRect.minX) / max(cropRect.width, 1),
            y: ((pointer.y - bounds.minY) - cropRect.minY) / max(cropRect.height, 1)
        )

        let composited = try composite(
            full: fullImage,
            fullPointer: fullNormalized,
            loupe: cropImage,
            loupePointer: cropNormalized
        )

        let representation = NSBitmapImageRep(cgImage: composited)
        guard let jpeg = representation.representation(
            using: .jpeg,
            properties: [.compressionFactor: 0.72]
        ) else {
            throw ScreenRegionCaptureError.encodingFailed
        }
        return jpeg
    }

    /// Captures a standalone high-resolution Retina close-up around `pointer`
    /// for the `inspect_pointer` tool.
    static func captureZoomCloseup(
        pointer: CGPoint,
        side: CGFloat = 420,
        outputPixels: Int = 768
    ) async throws -> Data {
        let content = try await shareableContent()
        guard let display = display(for: pointer, in: content) else {
            throw ScreenRegionCaptureError.noDisplay
        }

        let bounds = CGDisplayBounds(display.displayID)
        let cropSide = min(side, min(bounds.width, bounds.height))
        let cropRect = clampedCropRect(around: pointer, side: cropSide, in: bounds)

        let config = SCStreamConfiguration()
        config.sourceRect = cropRect
        config.width = outputPixels
        config.height = outputPixels
        config.showsCursor = false
        config.capturesAudio = false
        config.queueDepth = 1

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: makeFilter(display: display, content: content),
                configuration: config
            )
        } catch {
            throw ScreenRegionCaptureError.captureFailed(error.localizedDescription)
        }

        let normalized = CGPoint(
            x: ((pointer.x - bounds.minX) - cropRect.minX) / max(cropRect.width, 1),
            y: ((pointer.y - bounds.minY) - cropRect.minY) / max(cropRect.height, 1)
        )
        let marked = try composite(
            full: image,
            fullPointer: normalized,
            loupe: nil,
            loupePointer: .zero
        )
        let representation = NSBitmapImageRep(cgImage: marked)
        guard let jpeg = representation.representation(
            using: .jpeg,
            properties: [.compressionFactor: 0.82]
        ) else {
            throw ScreenRegionCaptureError.encodingFailed
        }
        return jpeg
    }

    private static func display(
        for pointer: CGPoint,
        in content: SCShareableContent
    ) -> SCDisplay? {
        guard !content.displays.isEmpty else { return nil }
        return content.displays.first { display in
            CGDisplayBounds(display.displayID).contains(pointer)
        } ?? content.displays[0]
    }

    private static func makeFilter(
        display: SCDisplay,
        content: SCShareableContent
    ) -> SCContentFilter {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownWindows = content.windows.filter {
            $0.owningApplication?.processID == ownPID
        }
        return SCContentFilter(display: display, excludingWindows: ownWindows)
    }

    private static func clampedCropRect(
        around pointer: CGPoint,
        side: CGFloat,
        in bounds: CGRect
    ) -> CGRect {
        let localX = pointer.x - bounds.minX
        let localY = pointer.y - bounds.minY
        let x = min(max(localX - side / 2, 0), max(bounds.width - side, 0))
        let y = min(max(localY - side / 2, 0), max(bounds.height - side, 0))
        return CGRect(x: x, y: y, width: side, height: side)
    }

    private static func shareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw ScreenRegionCaptureError.permissionDenied
        } catch {
            if !CGPreflightScreenCaptureAccess() {
                throw ScreenRegionCaptureError.permissionDenied
            }
            throw ScreenRegionCaptureError.captureFailed(error.localizedDescription)
        }
    }

    /// Draws the red/white pointer reticle on the full frame and places a
    /// crisp magnified close-up loupe in the opposite corner so it never
    /// blocks what the user is pointing at.
    private static func composite(
        full image: CGImage,
        fullPointer: CGPoint,
        loupe: CGImage?,
        loupePointer: CGPoint
    ) throws -> CGImage {
        let width = image.width
        let height = image.height
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ScreenRegionCaptureError.encodingFailed
        }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let mainCenter = CGPoint(
            x: min(max(fullPointer.x, 0), 1) * CGFloat(width),
            y: (1 - min(max(fullPointer.y, 0), 1)) * CGFloat(height)
        )
        drawReticle(in: context, at: mainCenter, radius: 16, lineWidth: 2.5)

        if let loupe {
            let loupeSize = CGFloat(min(280, min(width, height) / 2))
            let margin: CGFloat = 14
            // Place the zoom inset on the opposite side of the screen from the pointer.
            let placeRight = fullPointer.x < 0.5
            let placeTop = fullPointer.y >= 0.5
            let insetX = placeRight ? CGFloat(width) - loupeSize - margin : margin
            // CGContext origin is bottom-left.
            let insetY = placeTop ? CGFloat(height) - loupeSize - margin : margin
            let insetRect = CGRect(x: insetX, y: insetY, width: loupeSize, height: loupeSize)

            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -2),
                blur: 8,
                color: NSColor.black.withAlphaComponent(0.55).cgColor
            )
            context.draw(loupe, in: insetRect)
            context.restoreGState()

            // Crisp border around the magnified loupe.
            context.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.95).cgColor)
            context.setLineWidth(3)
            context.stroke(insetRect)

            // Exact crosshair inside the magnified loupe.
            let loupeCenter = CGPoint(
                x: insetRect.minX + min(max(loupePointer.x, 0), 1) * insetRect.width,
                y: insetRect.minY + (1 - min(max(loupePointer.y, 0), 1)) * insetRect.height
            )
            drawReticle(in: context, at: loupeCenter, radius: 14, lineWidth: 2.0)
        }

        guard let output = context.makeImage() else {
            throw ScreenRegionCaptureError.encodingFailed
        }
        return output
    }

    private static func drawReticle(
        in context: CGContext,
        at center: CGPoint,
        radius: CGFloat,
        lineWidth: CGFloat
    ) {
        let ring = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        )

        context.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        context.setLineWidth(lineWidth + 2.5)
        context.strokeEllipse(in: ring)

        context.setStrokeColor(NSColor.systemRed.cgColor)
        context.setLineWidth(lineWidth)
        context.strokeEllipse(in: ring)

        context.setFillColor(NSColor.systemRed.cgColor)
        context.fillEllipse(
            in: CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5)
        )
    }
}
