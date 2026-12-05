//
//  MeshBackdrop.swift
//  lazyvixy
//

import SwiftUI

struct MeshBackdrop: View {
    private let colors: [Color] = [
        Color(hex: 0x07080B),
        Color(hex: 0x0D1018),
        Color(hex: 0x08090D),
        Color(hex: 0x12101A),
        Color(hex: 0x1C2230),
        Color(hex: 0x0E1118),
        Color(hex: 0x090A0E),
        Color(hex: 0x171A24),
        Color(hex: 0x0B0C10),
    ]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                MeshGradient(
                    width: 3,
                    height: 3,
                    points: meshPoints(time),
                    colors: colors
                )

                ambientGlow(
                    color: Color(hex: 0x7259FF).opacity(0.32),
                    size: 320,
                    x: -170 + sin(time * 0.22) * 28,
                    y: -105 + cos(time * 0.18) * 18
                )

                ambientGlow(
                    color: Color(hex: 0x3BB9FF).opacity(0.18),
                    size: 280,
                    x: 190 + cos(time * 0.17) * 24,
                    y: 100 + sin(time * 0.21) * 20
                )

                ambientGlow(
                    color: Color(hex: 0xFF9D5C).opacity(0.08),
                    size: 210,
                    x: 110 + sin(time * 0.14) * 30,
                    y: -140
                )

                LinearGradient(
                    colors: [
                        Color.black.opacity(0.02),
                        Color.clear,
                        Color.black.opacity(0.24),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .background(Color(hex: 0x07080B))
    }

    private func meshPoints(_ time: Double) -> [SIMD2<Float>] {
        let a = Float(0.018 * sin(time * 0.24))
        let b = Float(0.015 * cos(time * 0.19))
        let c = Float(0.022 * sin(time * 0.16 + 1.3))
        let d = Float(0.017 * cos(time * 0.21 + 0.7))
        let e = Float(0.02 * sin(time * 0.13 + 2.2))

        return [
            SIMD2<Float>(0.0, 0.0),
            SIMD2<Float>(0.5 + a, 0.0),
            SIMD2<Float>(1.0, 0.0),
            SIMD2<Float>(0.0, 0.5 + b),
            SIMD2<Float>(0.5 + c, 0.5 + d),
            SIMD2<Float>(1.0, 0.5 + e),
            SIMD2<Float>(0.0, 1.0),
            SIMD2<Float>(0.5 + b, 1.0),
            SIMD2<Float>(1.0, 1.0),
        ]
    }

    private func ambientGlow(
        color: Color,
        size: CGFloat,
        x: CGFloat,
        y: CGFloat
    ) -> some View {
        Circle()
            .fill(
                RadialGradient(
                    colors: [color, color.opacity(0.12), .clear],
                    center: .center,
                    startRadius: 0,
                    endRadius: size / 2
                )
            )
            .frame(width: size, height: size)
            .blur(radius: 28)
            .blendMode(.screen)
            .offset(x: x, y: y)
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}
