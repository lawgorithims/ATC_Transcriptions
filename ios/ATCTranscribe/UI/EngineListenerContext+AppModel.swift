import Foundation

/// What the engine listener reads from the app on each tick.
extension AppModel: EngineListenerContext {
    /// Above any taxi speed and below any rotation speed of a piston single: 45 knots of ground speed
    /// means the wheels are off, or about to be. The listener only duty-cycles while this holds.
    static let engineListenerAirborneKt = 45.0

    var engineListenerAirborne: Bool {
        let gps = GPSReadout.merge(stratux: freshStratuxGPS, device: deviceLocation.fix)
        return (gps.groundSpeedKt ?? 0) >= Self.engineListenerAirborneKt
    }

    /// For the words on the engine screens. With no live speed the last one counts, as in `isAircraftMoving`: GPS that dropped
    /// out is not a landing. The listener itself does not go by that: it would listen on the ramp.
    var isMovingFast: Bool {
        engineListenerAirborne || (gpsReadout.groundSpeedKt == nil && (deviceLocation.lastKnownSpeedKt ?? 0) >= Self.engineListenerAirborneKt)
    }

    /// The filed aircraft, if it has engine details. With nothing filed, the only aircraft in the hangar that has them. Never a
    /// guess between two, and never another one than the filed one: a baseline learned on the wrong airplane is worse than none.
    var engineListenerAircraft: AircraftProfile? {
        if let a = selectedAircraft { return a.powerplant?.isValid == true ? a : nil }
        let described = aircraftProfiles.filter { $0.powerplant?.isValid == true }
        return described.count == 1 ? described[0] : nil
    }

    /// Live transcription owns the microphone while it runs.
    var engineListenerMicBusy: Bool { isLiveCapturing }
}
