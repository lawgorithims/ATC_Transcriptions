import Foundation

/// When the engine listener may keep the microphone open. The microphone and audio hardware staying
/// awake is the battery cost, not the FFTs, so this decides listening windows; the DSP is cheap.
///
/// Budget: at most ~3%/h of iPad battery on top of normal EFB use. How:
///  - Mag check: listen continuously, but only until its result shows (~1 min).
///  - In flight: when the watch wants a look (`EngineFlightWatch`): 8 s of every 32, and without a pause while it learns a new RPM or
///    something is suspicious. On average over simulated flights that was a little less than half of the time: a quarter in steady cruise,
///    and two thirds or more in rough air and while RPM is changed again and again.
///  - The sound screen and the test runs: without a pause while they are open.
///  - None of these: do not listen at all.
///  - Back off entirely in Low Power Mode, at thermal state `.serious` or worse (an iPad on a sunny
///    glareshield), or below 20% battery while unplugged. The UI shows "paused" with the reason so
///    the pilot never mistakes silence for "engine normal". Only heat stops a run-up: it takes minutes, and a check that
///    breaks off leaves the switch on one mag.
///
/// Pure value logic so it can be unit-tested without a device.
struct ListenerPowerPolicy {
    static let minBatteryUnplugged: Float = 0.20
    /// So long is a run-up at most. After this somebody forgot it, and then the battery counts again.
    static let runUpSeconds = 900.0

    struct Inputs: Equatable {
        var lowPowerMode = false
        var thermal = ProcessInfo.ThermalState.nominal
        /// 0...1, or negative when unknown (simulator, monitoring off).
        var batteryLevel: Float = -1
        var charging = false
        /// A flight in which the engine is watched, and the watch wants a look now.
        var isFlying = false
        var isLookDue = false
        /// A mag check without a result, or a test run.
        var runUpOpen = false
        /// The sound screen.
        var soundOpen = false
        /// Seconds since the pilot last did something: opened the screen, tapped, or came back to it.
        var elapsed: TimeInterval = 0
    }

    enum PauseReason: Equatable {
        case lowPowerMode, hot, lowBattery
        /// For the list of what was not recorded.
        var words: String { self == .hot ? "the device was too hot" : self == .lowBattery ? "the battery was below 20%" : "Low Power Mode was on" }
    }

    enum Decision: Equatable {
        case listen
        /// Microphone off between looks, or nothing to listen for.
        case idle
        /// Microphone off because of a device condition the pilot should see.
        case paused(PauseReason)
    }

    static func decide(_ i: Inputs) -> Decision {
        // Nothing wants the microphone, so there is nothing to pause: a finished mag check ends like that on a low battery too.
        guard i.runUpOpen || i.soundOpen || i.isFlying else { return .idle }
        let mayPause = !(i.runUpOpen && i.elapsed < runUpSeconds)
        if i.lowPowerMode && mayPause { return .paused(.lowPowerMode) }
        if i.thermal == .serious || i.thermal == .critical { return .paused(.hot) }
        if !i.charging && i.batteryLevel >= 0 && i.batteryLevel < minBatteryUnplugged && mayPause { return .paused(.lowBattery) }
        assert(!i.isLookDue || i.isFlying)
        return i.runUpOpen || i.soundOpen || i.isLookDue ? .listen : .idle
    }
}
