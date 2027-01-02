import Foundation

/// What the engine listener reads from the app on each tick.
extension AppModel: EngineListenerContext {
    /// Above any taxi speed and below any rotation speed of a piston single: 45 knots of ground speed
    /// means the wheels are off, or about to be.
    static let engineListenerAirborneKt = 45.0

    /// Only what is known right now. A number from a minute ago is not: in a flight whose GPS dropped out, the listener goes on without.
    var engineListenerConditions: FlightConditions {
        let live = gpsAlertSource(), r = gpsReadout
        return FlightConditions(groundKt: live?.speedKt, altitudeFt: r.isLastKnown || r.isAltitudeOld ? nil : r.altitudeFtMSL,
                                heightFt: live?.aboveGroundFt)
    }

    /// For the words on the engine screens. With no live speed the last one counts, as in `isAircraftMoving`: GPS that dropped
    /// out is not a landing.
    var isMovingFast: Bool {
        let gps = GPSReadout.merge(stratux: freshStratuxGPS, device: deviceLocation.fix)
        if (gps.groundSpeedKt ?? 0) >= Self.engineListenerAirborneKt { return true }
        return gpsReadout.groundSpeedKt == nil && (deviceLocation.lastKnownSpeedKt ?? 0) >= Self.engineListenerAirborneKt
    }

    /// An airplane can be saved with a type alone, and then the plan has no more than that.
    var engineListenerFiled: AircraftProfile? {
        if let a = selectedAircraft { return a }
        guard let plan = flightPlan, !(plan.callsign.isEmpty && plan.aircraftType.isEmpty) else { return nil }
        if plan.callsign.isEmpty, let a = aircraftProfiles.first(where: { $0.callsign.isEmpty && $0.type == plan.aircraftType }) { return a }
        return Self.stranger(plan)
    }

    /// A plan can name an aircraft that is not in the hangar any more. Nothing is known about its engine. Its id is made from its name: the same one
    /// each time, and not the one of the next airplane that is missing.
    private static func stranger(_ plan: FlightPlan) -> AircraftProfile {
        var id = [UInt8](repeating: 0, count: 16)
        for (i, c) in (plan.callsign.isEmpty ? plan.aircraftType : plan.callsign).uppercased().utf8.enumerated() { id[i % 16] = id[i % 16] &* 31 &+ c }
        return AircraftProfile(id: NSUUID(uuidBytes: id) as UUID, callsign: plan.callsign, type: plan.aircraftType)
    }

    /// Never a guess between two: with the wrong engine details the listener looks for the engine in the wrong place.
    var engineListenerOnly: AircraftProfile? {
        let described = aircraftProfiles.filter(\.canListenToEngine)
        return described.count == 1 ? described[0] : nil
    }

    /// The one that it would listen to if a flight began now, and never another one than the filed one.
    var engineListenerAircraft: AircraftProfile? {
        guard let a = engineListenerFiled else { return engineListenerOnly }
        return a.canListenToEngine ? a : nil
    }

    /// Live transcription owns the microphone while it runs.
    var engineListenerMicBusy: Bool { isLiveCapturing }
}
