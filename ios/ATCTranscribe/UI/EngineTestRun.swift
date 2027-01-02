import AVFoundation

/// The runs of a day at the airplane, in order. Each is one recording, with its name in the log: at home nobody can tell any
/// more what a recording was meant to show.
///
/// What they are for: is the RPM right, does a healthy engine get a false finding, and how much do the place of the device
/// and chance change the numbers? One healthy airplane cannot say how well a fouled plug is found.
enum EngineTestRun: String, CaseIterable, Identifiable {
    case home = "0 at home"
    case steady = "1 steady engine"
    case usualPlace = "2 mag check"
    case secondPlace = "3 mag check, second place"
    case thirdPlace = "4 mag check, third place"
    case engineOff = "5 engine off"

    /// A diesel has no mags to check.
    static func atTheAirplane(_ s: PowerplantSpec) -> [EngineTestRun] {
        [.steady] + (s.hasMags ? [.usualPlace, .secondPlace, .thirdPlace] : []) + [.engineOff]
    }

    var id: String { rawValue }
    var isMagCheck: Bool { self == .usualPlace || self == .secondPlace || self == .thirdPlace }
    /// The engine runs, so the safety page comes first.
    var needsEngine: Bool { self != .home && self != .engineOff }

    var title: String {
        switch self {
        case .home: return "Try it at home first"
        case .steady: return "Steady engine"
        case .usualPlace: return "Mag check, same place"
        case .secondPlace: return "Mag check, second place, RIGHT first"
        case .thirdPlace: return "Mag check, third place"
        case .engineOff: return "Engine off"
        }
    }

    var duration: String {
        switch self {
        case .home: return "1 minute"
        case .steady: return "3 minutes"
        case .usualPlace, .secondPlace, .thirdPlace: return "1 minute to cool, then 1 minute"
        case .engineOff: return "10 seconds"
        }
    }

    /// In seconds. Well over what the run takes: then somebody forgot Done, and what is said now is none of the test's business.
    var limit: Double { isMagCheck ? 900 : self == .steady ? 600 : 120 }

    // MARK: words

    func steps(_ s: PowerplantSpec) -> [String] {
        let low = EngineTestRun.rpm(0.37, s), medium = EngineTestRun.rpm(0.445, s), high = EngineTestRun.rpm(0.555, s)
        switch self {
        case .home:
            return ["Tap Start. Allow the microphone when the device asks.",
                    "Talk for 10 seconds. Then clap once, close to the device.",
                    "Tap Done.",
                    "Open Recordings, tap Share, and send it to your computer. Then you know that this works too."]
        case .steady:
            // With the other engine at idle, the RPM on the screen is often the wrong one's: nothing here says which to look for.
            return ["Put the device where you would normally have it. It must not slide." + (s.engineCount == 2 ? " Both engines at the same RPM, for this whole run." : "") + " Tap Start.",
                    "\(low), 20 seconds.",
                    "\(medium), 20 seconds.",
                    "\(high), 20 seconds.",
                    "Run-up RPM, \(s.hasMags ? "switch on BOTH, " : "")1 minute. Touch nothing.",
                    "100 RPM less, 15 seconds. Then run-up RPM again, 15 seconds.",
                    "\(low). Tap Done."]
        case .usualPlace: return magCheck("Leave the device where it is.", ["LEFT", "RIGHT"], s)
        case .secondPlace: return magCheck("Put the device in another place: your lap, a seat or a mount.", ["RIGHT", "LEFT"], s)
        case .thirdPlace: return magCheck("Put the device in a third place. The glareshield only if it is fixed there.", ["LEFT", "RIGHT"], s)
        case .engineOff: return ["Shut down by your checklist.", "Tap Start. Be quiet for 10 seconds. Tap Done."]
        }
    }

    private func magCheck(_ place: String, _ mags: [String], _ s: PowerplantSpec) -> [String] {
        ["First 1 minute at \(EngineTestRun.rpm(0.37, s)) to \(EngineTestRun.rpm(0.445, s)), switch on BOTH, so that the engine cools. " + place,
         (s.engineCount == 2 ? "One engine at idle. The other one: switch" : "Switch") + " on BOTH, run-up RPM. Tap Start, then tap BOTH.",
         "Go on with \(mags[0]), BOTH, \(mags[1]), BOTH. Each time: turn the switch, tap its name, wait for the check mark, count to two.",
         "Wait for the result. It comes by itself after the last BOTH. One glance at the tach answers its question. Tap Done."]
    }

    /// Stays on the screen while the run is recorded: the page with the steps is gone by then.
    func reminder(_ s: PowerplantSpec) -> String {
        let low = EngineTestRun.rpm(0.37, s), medium = EngineTestRun.rpm(0.445, s), high = EngineTestRun.rpm(0.555, s)
        switch self {
        case .home: return "Talk for 10 seconds, clap once, then tap Done."
        case .steady: return (s.engineCount == 2 ? "Both engines: " : "") + "\(low), \(medium), \(high): 20 seconds each. Run-up RPM: 1 minute. 100 RPM less, then run-up RPM: 15 seconds each. \(low): Done."
        case .usualPlace, .thirdPlace: return "In this order: BOTH, LEFT, BOTH, RIGHT, BOTH."
        case .secondPlace: return "In this order: BOTH, RIGHT, BOTH, LEFT, BOTH."
        case .engineOff: return "Be quiet for 10 seconds, then tap Done."
        }
    }

    /// What has to be there afterward.
    var ending: String {
        switch self {
        case .home: return "The list then shows a check mark for this. If it does not, find out why before you drive to the airport. "
            + "Bring a second person, and a phone in a mount that films tach and key."
        case .steady: return "At run-up RPM, the line at the bottom has to say that the sound level is good. If it says too loud or very quiet, move the "
            + "device and do this run again before the next one."
        case .usualPlace, .secondPlace, .thirdPlace:
            return "The run counts when the list then has a check mark for it, also when the result found something. If it has a warning, do the "
                + "run again. If something was found, look at your tach and your POH: they decide, and not Obelisk."
        case .engineOff: return "Very quiet is right here. After this, add the notes: Recordings, then Notes."
        }
    }

    /// A share of redline, to the next 50 RPM. "1000 RPM"; for a geared engine also what the prop does, which some tachs show.
    static func rpm(_ share: Double, _ s: PowerplantSpec) -> String {
        func round50(_ v: Double) -> Int { Int((v / 50).rounded()) * 50 }
        let crank = share * Double(s.rpmMax)
        return s.gearRatio == 1 ? "\(round50(crank)) RPM" : "\(round50(crank)) RPM (\(round50(crank * s.gearRatio)) at the prop)"
    }

    /// "4 cylinders, 2 blades, direct drive, redline 2700 RPM"
    static func summary(_ s: PowerplantSpec) -> String {
        let gear = s.gearRatio == 1 ? "direct drive" : "geared \(String(format: "%.3f", s.gearRatio))"
        return (s.engineCount == 2 ? "2 engines, each " : "") + "\(s.cylinders) cylinders, \(s.propBlades) blades, \(gear), redline \(s.rpmMax) RPM"
            + (s.ignition == .magnetos ? "" : ". Ignition: \(s.ignition.rawValue)")
    }

    /// A diesel has no mags, so nothing is said about them.
    static func safety(hasMags: Bool) -> [String] {
        ["This does not replace your run-up. Do the normal one first, by checklist and \(hasMags ? "tach" : "gauges"). If it finds something, stop here.",
         "Open each run in the list and read it now, so that nobody has to read with the engine running. Then tap Not now.",
         "Take a second person if you can: one holds the airplane, one taps.",
         "Run-up area, nose into the wind, nobody behind. Hold the brakes and look outside at every step.",
         "The device must not slide. Never loose on the glareshield."]
            + (hasMags ? ["Only a few seconds on one mag. One minute at low RPM on BOTH between runs. Watch oil temperature and CHT.",
                          "Do not turn the key past the last mag to OFF. If it happens: throttle to idle first, then follow your POH."]
                : ["Watch the temperatures of the engine and its gearbox."])
            + ["Radio, traffic and people come first. Stop the test whenever you need to.",
               "Notes come after shutdown. A phone in a mount that films the \(hasMags ? "tach and the key" : "gauges") helps more than any note.",
               "On the ground only."]
    }

    // MARK: is it done?

    enum State: Equatable {
        case open
        /// Recorded, and of use.
        case done(String)
        /// Recorded, and not of use.
        case again(String)
    }

    /// `recordings`: newest first. Every airplane and every day is a new series, so a rehearsal with the practice engine counts for
    /// nothing at the airplane. At home it is the device that is tried, once for all of them.
    func state(_ recordings: [EngineRecording], of airplane: AircraftProfile, now: Date = Date()) -> State {
        let mine = recordings.filter {
            let h = $0.header
            guard h.about["run"] == rawValue else { return false }
            // By its id too: a tail number that was corrected between two runs is no new airplane.
            let isSame = h.about["aircraft"] == airplane.id.uuidString || (h.callsign == airplane.callsign && h.type == airplane.type)
            return self == .home || (isSame && Calendar.current.isDate(h.started, inSameDayAs: now))
        }
        guard let newest = mine.first else { return .open }
        guard let good = mine.first(where: { problem($0) == nil }) else { return .again(problem(newest) ?? "") }
        return .done(EngineRecordingWords.clock(Int(good.seconds)) + " recorded")
    }

    /// With less, most of the steps are missing. A mag check is complete when its result shows, however long it took.
    private var minSeconds: Double { self == .steady ? 120 : self == .home ? 10 : self == .engineOff ? 8 : 0 }

    /// What is wrong with the sound, for this run. At home and with the engine off there is no engine to be heard, and one clap close to the
    /// device is no noise.
    func soundProblem(_ q: EngineRecording.Quality) -> String? {
        if self == .home && q.verdict == .quiet { return "Very quiet, even with the clap. Is the microphone covered?" }
        return q.verdict == .silent || (needsEngine && !EngineRecordingWords.isGood(q)) ? EngineRecordingWords.quality(q) : nil
    }

    /// Why a recording does not count as this run.
    private func problem(_ r: EngineRecording) -> String? {
        guard let q = r.quality else { return "The app was closed in the middle of it." }
        if q.verdict != .silent && r.seconds < minSeconds {
            return "Only \(EngineRecordingWords.clock(Int(r.seconds))) long. This run takes about \(duration)."
        }
        if let sound = soundProblem(q) { return sound }
        guard isMagCheck else { return nil }
        guard let result = r.result else { return "The check was ended before its result." }
        // Without a last BOTH the drops still count, if the tach came back: the result says so.
        return result.closing?.hasPrefix("differs") == true ? "BOTH was not the same after the last mag. Do the check again." : nil
    }
}

/// What could spoil a recording and can be seen before the engine runs.
struct EngineReadyCheck: Equatable {
    var microphone = AVAudioApplication.recordPermission.granted
    var power = ListenerPowerPolicy.Inputs()
    var freeBytes: Int?

    @MainActor
    static func now() -> EngineReadyCheck {
        EngineReadyCheck(microphone: AVAudioApplication.shared.recordPermission, power: SystemDeviceConditions().powerInputs(), freeBytes: EngineRecorder.freeBytes)
    }

    var problems: [String] {
        var p: [String] = [], i = power
        i.runUpOpen = true
        if microphone == .undetermined { p.append("Obelisk is not allowed to use the microphone yet.") }
        if microphone == .denied { p.append("Obelisk is not allowed to use the microphone. You can allow it in this device's Settings app.") }
        if ListenerPowerPolicy.decide(i) != .listen { p.append("The device is too hot to record. Put it in the shade.") }       // nothing else stops a run
        if let freeBytes, freeBytes < 2 * EngineRecorder.minFreeBytes { p.append("Less than 1 GB is free. Make room for the recordings.") }
        return p
    }

    /// Shown while there is no problem.
    var line: String { "Ready: the microphone is allowed" + (freeBytes.map { ", with \($0 / 1_000_000_000) GB free." } ?? ".") }
}
