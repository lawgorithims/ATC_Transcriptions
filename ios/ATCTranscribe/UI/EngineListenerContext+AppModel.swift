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

    /// The filed aircraft when it has engine details; otherwise the only aircraft in the hangar that
    /// does. Never a guess between two: a baseline learned on the wrong aeroplane is worse than none.
    var engineListenerAircraft: AircraftProfile? {
        if let a = selectedAircraft, a.powerplant?.isValid == true { return a }
        let described = aircraftProfiles.filter { $0.powerplant?.isValid == true }
        return described.count == 1 ? described[0] : nil
    }

    /// Live transcription owns the microphone while it runs.
    var engineListenerMicBusy: Bool { isLiveCapturing }
}
