//
//  NotchShape.swift
//  lazyvixy
//

import SwiftUI

struct NotchShape: InsettableShape {
    var bottomRadius: CGFloat
    var topRadius: CGFloat = 0
    var insetAmount: CGFloat = 0

    var animatableData: CGFloat {
        get { bottomRadius }
        set { bottomRadius = newValue }
    }

    func inset(by amount: CGFloat) -> NotchShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }

    func path(in rawRect: CGRect) -> Path {
        // Keep the top edge flush with the display bezel while insetting the
        // left, right, and bottom edges cleanly for inner strokes.
        let rect = CGRect(
            x: rawRect.minX + insetAmount,
            y: rawRect.minY,
            width: max(0, rawRect.width - insetAmount * 2),
            height: max(0, rawRect.height - insetAmount)
        )
        let bottom = max(0, min(bottomRadius - insetAmount, rect.width / 2, rect.height))
        let top = max(0, min(topRadius, rect.width / 2, rect.height / 2))
        var path = Path()

        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - top, y: rect.minY))
        if top > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.minY + top),
                control: CGPoint(x: rect.maxX, y: rect.minY)
            )
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottom))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - bottom, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + bottom, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - bottom),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + top))
        if top > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + top, y: rect.minY),
                control: CGPoint(x: rect.minX, y: rect.minY)
            )
        }
        path.closeSubpath()
        return path
    }
}

enum NotchMetrics {
    static let expanded = CGSize(width: 640, height: 400)
    static let minBarHeight: CGFloat = 30
    static let rightEarWidth: CGFloat = 152
    static let fallbackBarWidth: CGFloat = 176

    static func barHeight(notchInset: CGFloat) -> CGFloat {
        max(notchInset, minBarHeight)
    }

    static func barWidth(notchWidth: CGFloat) -> CGFloat {
        notchWidth > 0
            ? notchWidth + rightEarWidth
            : fallbackBarWidth
    }

    /// Horizontal offset of the collapsed bar's center relative to the screen
    /// midpoint when the panel window is temporarily sized to the expanded width.
    static func collapsedCenterOffset(notchWidth: CGFloat) -> CGFloat {
        notchWidth > 0 ? rightEarWidth / 2 : 0
    }
}

enum NotchMotion {
    static func animation(expanding: Bool) -> Animation {
        expanding
            ? .spring(duration: 0.36, bounce: 0)
            : .spring(duration: 0.28, bounce: 0)
    }

    static let collapsedRadius: CGFloat = 12
    static let expandedRadius: CGFloat = 28
}
