//
//  GestureCalibration.swift
//  lazyvixy
//
//  Personal gesture thresholds measured by the in-app calibration flow.
//

import Foundation

/// Thresholds measured from the user's own hand. Distances are normalized to
/// hand size, so they stay valid as the hand moves closer or farther from the
/// camera.
struct GestureCalibration: Codable, Equatable {
    var pinchThreshold: Double
    var scrollDeadzone: Double
    var scrollRange: Double
    var openPinchRatio: Double
    var pinchedPinchRatio: Double
    var handSize: Double
    var calibratedAt: Date

    static let fallback = GestureCalibration(
        pinchThreshold: 0.65,
        scrollDeadzone: 0.06,
        scrollRange: 0.35,
        openPinchRatio: 1,
        pinchedPinchRatio: 0.3,
        handSize: 0,
        calibratedAt: .distantPast
    )
}

enum GestureCalibrationStore {
    private static let key = "lazyvixy.gestureCalibration"

    static func load() -> GestureCalibration? {
        guard let data = UserDefaults.standard.data(forKey: key) else {
            return nil
        }
        return try? JSONDecoder().decode(GestureCalibration.self, from: data)
    }

    static func save(_ calibration: GestureCalibration) {
        guard let data = try? JSONEncoder().encode(calibration) else {
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }
}

/// Progress reported by `GestureEngine` while the calibration flow runs.
enum CalibrationEvent {
    case started
    case step(index: Int, title: String, detail: String)
    case progress(Double)
    case finished(GestureCalibration)
    case cancelled
    case failed(String)
}
