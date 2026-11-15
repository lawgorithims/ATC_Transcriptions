import Foundation

/// When the engine listener may keep the microphone open. The microphone and audio hardware staying
/// awake is the battery cost, not the FFTs, so this decides listening windows; the DSP is cheap.
///
/// Budget: at most ~3%/h of iPad battery on top of normal EFB use. How:
///  - Mag check: listen continuously, but only while the run-up sheet is open (~1 min).
///  - In flight: duty-cycle 8 s of every 30 s, switching to continuous only after a suspicious
///    window, and back once it clears.
///  - Not airborne and no mag check: do not listen at all.
///  - Back off entirely in Low Power Mode, at thermal state `.serious` or worse (an iPad on a sunny
///    glareshield), or below 20% battery while unplugged. The UI shows "paused" with the reason so
///    the pilot never mistakes silence for "engine normal".
///
/// Pure value logic so it can be unit-tested without a device.
struct ListenerPowerPolicy {
    static let dutyListenSeconds = 8.0
    static let dutyPeriodSeconds = 30.0
    static let minBatteryUnplugged: Float = 0.20

    struct Inputs: Equatable {
        var lowPowerMode = false
        var thermal = ProcessInfo.ThermalState.nominal
        /// 0...1, or negative when unknown (simulator, monitoring off).
        var batteryLevel: Float = -1
        var charging = false
        var airborne = false
        var magCheckOpen = false
        /// The last window was suspicious: stay on continuously until it clears.
        var suspicious = false
        /// Seconds since monitoring started, for the duty cycle.
        var elapsed: TimeInterval = 0
    }

    enum PauseReason: Equatable { case lowPowerMode, hot, lowBattery }

    enum Decision: Equatable {
        case listen
        /// Microphone off between duty-cycle windows, or nothing to listen for.
        case idle
        /// Microphone off because of a device condition the pilot should see.
        case paused(PauseReason)
    }

    static func decide(_ i: Inputs) -> Decision {
        if i.lowPowerMode { return .paused(.lowPowerMode) }
        if i.thermal == .serious || i.thermal == .critical { return .paused(.hot) }
        if !i.charging && i.batteryLevel >= 0 && i.batteryLevel < minBatteryUnplugged { return .paused(.lowBattery) }
        if i.magCheckOpen { return .listen }
        guard i.airborne else { return .idle }
        if i.suspicious { return .listen }
        let phase = i.elapsed.truncatingRemainder(dividingBy: dutyPeriodSeconds)
        assert(phase >= 0 || i.elapsed < 0)
        return phase < dutyListenSeconds ? .listen : .idle
    }
}
