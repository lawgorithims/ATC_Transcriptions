import Foundation

/// Everything the app says about the engine in flight, apart from the screens, so that tests can read every sentence.
///
/// The rules:
///  - The app only heard that the sound or the RPM changed. It never says what is broken, that the engine failed, or that it is fine, not
///    even when it sounds as before again.
///  - Engines fail so seldom that most notices will be false alarms, even from a good listener. So every page says early that this can be
///    one, and names the harmless reasons first. Only carburetor ice comes before them, where RPM slips: it is the likeliest, and it gets worse.
///  - What to do comes before what was heard. It sends the pilot to the gauges and to the POH, and gives no order that is wrong for some
///    engine: a Rotax has no mixture knob, and nobody tries single mags in the air because of an app.
enum EngineFlightWords {
    // MARK: a notice

    static func headline(_ m: EngineMoment) -> String {
        switch m.kind {
        case .uneven: return m.isSure ? "RPM is less steady than before" : "RPM may have been less steady"
        case .changed, .louder, .roughSinceDrop, .loudest: return m.isSure ? "Engine sound has changed" : "Engine sound may have changed"
        case .rpmSlides: return "RPM has been slipping"
        case .rpmDips: return "RPM drops and comes back"
        case .rpmSwings: return "RPM swings up and down"
        }
    }

    /// Under the headline, in flight. The one thing to do comes first: a glance is enough for that.
    static func detail(_ m: EngineMoment, _ engine: PowerplantSpec) -> String { check(engine) + " " + what(m, engine) }

    private static func check(_ engine: PowerplantSpec) -> String {
        if engine.ignition == .diesel { return "Check power and gauges." }
        return hasCarburetor(engine) ? "Check carburetor heat, throttle and gauges." : "Check throttle and gauges."
    }

    /// What was heard, in numbers.
    static func what(_ m: EngineMoment, _ engine: PowerplantSpec) -> String {
        switch m.kind {
        case .uneven:
            guard let jumps = m.jumps, let usual = m.usualJumps else { return "RPM flutters more than before." }
            return "RPM flutters by about \(max(1, Int(jumps.rounded()))). Before, it was "
                + (usual < 1 ? "less than 1." : "about \(Int(usual.rounded())).") + " Your tach can show more or less of it."
        case .rpmSlides:
            return change(m, engine).map { "RPM went \($0)" + (m.slidFor.map { " in \(minutes($0))" } ?? "") + ", in level flight." }
                ?? "RPM is going down in level flight."
        case .rpmDips:
            return "RPM dropped at least \(RPMDips.needed) times" + (m.slidFor.map { " in \(minutes($0))" } ?? "")
                + (change(m, engine).map { ", \($0)," } ?? "") + " and came back each time."
        case .rpmSwings:
            return "RPM keeps swinging" + (range(m, engine).map { " " + $0 } ?? "") + (m.slidFor.map { ", for at least \(minutes($0)) now" } ?? "")
                + ". The propeller governor should hold it steady."
        case .roughSinceDrop:
            return change(m, engine).map { "RPM fell \($0), and it has sounded rougher since." } ?? "RPM fell, and it has sounded rougher since."
        case .changed, .louder:
            return "It sounds rougher than earlier in this flight" + (m.rpm.map { ", at \(rpm($0, engine))" } ?? "") + "."
        case .loudest:
            let ever = "rougher than at almost any time before in this flight"
            if isDown(m), let change = change(m, engine) { return "RPM went down \(change), and it sounds " + ever + "." }      // the tach shows that too
            return "It sounds " + ever + (m.rpm.map { ", at \(rpm($0, engine))" } ?? "") + "."
        }
    }

    /// RPM is lower than in the last steady stretch, by more than a hand on the throttle leaves unnoticed.
    static func isDown(_ m: EngineMoment) -> Bool {
        guard let from = m.usualRPM, let to = m.rpm else { return false }
        return to < 0.96 * from
    }

    private static func change(_ m: EngineMoment, _ engine: PowerplantSpec) -> String? {
        guard let from = m.usualRPM, let to = m.rpm else { return nil }
        return "from \(MagCheckWords.rpm(from)) to \(MagCheckWords.rpm(to))" + atTheProp(from, to, engine)
    }

    /// RPM can swing up from its usual value, or down, or both.
    private static func range(_ m: EngineMoment, _ engine: PowerplantSpec) -> String? {
        guard let low = m.rpm, let top = m.topRPM else { return nil }
        return "between \(MagCheckWords.rpm(low)) and \(MagCheckWords.rpm(top))" + atTheProp(low, top, engine)
    }

    private static func atTheProp(_ a: Double, _ b: Double, _ engine: PowerplantSpec) -> String {
        let gear = engine.gearRatio
        return gear == 1 ? "" : " (\(MagCheckWords.rpm(a * gear)) to \(MagCheckWords.rpm(b * gear)) at the prop)"
    }

    /// The tachs of some geared engines show the prop.
    private static func rpm(_ v: Double, _ engine: PowerplantSpec) -> String {
        MagCheckWords.rpm(v) + " RPM" + (engine.gearRatio == 1 ? "" : " (\(MagCheckWords.rpm(v * engine.gearRatio)) at the prop)")
    }

    /// For VoiceOver.
    static func spoken(_ m: EngineMoment, _ engine: PowerplantSpec) -> String { headline(m) + ". " + detail(m, engine) }

    static func hasCarburetor(_ engine: PowerplantSpec) -> Bool { engine.induction == .carbureted && engine.ignition != .diesel }

    // MARK: more about it

    /// In flight, one line for each step. Each can be read by itself. Best glide comes last: with an engine that only sounds different
    /// nobody should slow down and look for a field.
    static func whatToDo(_ m: EngineMoment, _ engine: PowerplantSpec) -> [String] {
        let power = engine.ignition == .diesel ? "load, " : engine.propeller == .constantSpeed ? "manifold pressure, " : ""
        return ["Fly first. This can be a false alarm."]
            + (hasCarburetor(engine) ? ["Carburetor heat full on, as your POH says. While ice melts, \(engine.propeller == .constantSpeed ? "manifold pressure" : "RPM") "
                                        + "can fall more and the engine can run rougher, for half a minute or longer. Your POH says how long to leave it on."] : [])
            + ["Check airspeed, RPM, \(power)oil pressure, temperatures and fuel, and EGT and CHT if you have them. Normal oil pressure and "
               + "temperature do not rule out a weak cylinder.",
               "All as before, and you feel nothing? Fly on, and look again in 5 minutes.",
               "It runs rough, or there is less power? Turn toward an airport, and use the rough-engine checklist of your POH.",
               "You cannot hold altitude? Best glide speed first, then a field."]
    }

    static func canBe(_ m: EngineMoment, _ engine: PowerplantSpec) -> String {
        let hasPlugs = engine.ignition != .diesel, hasInjectors = !hasCarburetor(engine)
        // A governor holds RPM. When that is lower, the pilot has moved the lever, and with ice manifold pressure falls.
        let ice = !hasCarburetor(engine) ? "" : engine.propeller == .constantSpeed ? "It can be carburetor ice, above all when manifold pressure fell too. "
            : m.kind == .roughSinceDrop || isDown(m) ? "RPM fell as well, so think of carburetor ice. "
            : "It can be carburetor ice, above all when RPM fell too. "
        switch m.kind {
        case .uneven:
            return (engine.propeller == .constantSpeed ? "If RPM swings up and down in a steady rhythm and the engine feels smooth, it is often the "
                    + "propeller governor and not the engine. " : "") + "Rough air can look the same. "
                + (hasPlugs ? "If your engine has a mixture control and you have just leaned it, look at that first. " : "") + ice
                + "It can also be cylinders that miss now and then: " + (hasPlugs ? "a plug or an ignition lead, " : "") + "dirt or water in the fuel, "
                + "or too little fuel."
        case .changed, .louder, .loudest, .roughSinceDrop:
            return "It can be only the sound: the device was moved, a vent or a window was opened, power was changed, or something hums near the "
                + "microphone. " + ice + "It can also be one cylinder that does less than the others: " + (hasPlugs ? "a plug, " : "")
                + (hasInjectors ? "an injector " : "") + "or a valve, for example."
        case .rpmDips:
            // Who answers each drop with the throttle or the heat has moved it each time too, so the order of things is what counts.
            return "Did RPM drop because you moved the throttle" + (hasCarburetor(engine) ? " or the carburetor heat" : "") + "? Then it can be only that. "
                + "If it dropped first, it was something else: one cylinder can stop now and then, because of a valve that sticks, " + (hasPlugs ? "a plug, " : "")
                + "or dirt or water in the fuel." + (hasCarburetor(engine) ? " Carburetor ice that breaks off does it too." : "")
        case .rpmSwings:
            return "Did you move \(hasPlugs ? "the throttle or the propeller lever" : "the power lever")? Then it can be only that. If the engine feels "
                + "smooth, it is often the propeller governor, or air in its oil, and not the engine. It can also be an engine that surges, because it "
                + "gets too little fuel or air, or one cylinder that stops now and then."
        case .rpmSlides:
            return (hasCarburetor(engine) ? "Carburetor ice does this, also on a warm day with moist air. So does" : "This can be")
                + " a throttle that creeps back, or one that was eased back in small steps. It can also be an engine that loses power for another reason"
                + (hasInjectors ? ", a blocked air filter for example." : ".")
        }
    }

    /// After the flight nobody has to fly first.
    static func afterward(_ m: EngineMoment, _ engine: PowerplantSpec) -> String {
        "Tell your mechanic what you saw and felt, with the time and the RPM from this page. "
            + (engine.hasMags ? "Run a mag check before the next flight. " : "") + "If the engine ran rough, find out why before you fly again."
    }

    /// "At 2:32 PM, 2410 RPM, 4500 ft." RPM that drops or swings has its numbers above, and they are not those of this moment.
    static func circumstances(_ m: EngineMoment, _ engine: PowerplantSpec) -> String {
        let feet = m.altitudeFt.map { "\(Int(($0 / 100).rounded()) * 100) ft" }, isMoving = m.kind == .rpmDips || m.kind == .rpmSwings
        return "At " + [time(m.date), isMoving ? nil : m.rpm.map { rpm($0, engine) }, feet].compactMap { $0 }.joined(separator: ", ")
            + (m.isSure ? "" : ". This was not sure enough to tell you in flight") + "."
    }

    static func title(_ v: EngineTimeline.Value) -> String {
        switch v {
        case .rpm: return "RPM"
        case .jumps: return "How unsteady RPM is within a second"
        case .between: return "Sound between the beats (only its change counts)"
        }
    }

    static func timeline(marks: Int) -> String {
        "Each point is one look at the sound, or several on a long flight. Where RPM moved far within a look, the point is its lowest. " + (marks == 0 ? "" : marks == 1 ? "The upright line is where it was noticed. "
            : "The upright lines are where something was noticed. ") + "Tap a picture to read it."
    }

    static let limits = "Obelisk hears that something changed, and never what it is. It is wrong at times, and it misses many problems. "
        + "When it says nothing, that does not mean that the engine is fine."

    /// Beside the bars. In simulated flights the average bar of a stopped cylinder was often below the line, so the line proves nothing.
    static let tones = "Each bar is a tone between the beats of the engine, low ones on the left, and the mark on it is the same tone before. The line is "
        + "only a guide: a stopped cylinder can stay below it. Wind, less power, another RPM or another place of the device change the tones too."

    // MARK: after landing

    static func landed(_ r: EngineFlightReport) -> String {
        r.moments.count == 1 ? "1 thing noticed about the engine in flight" : "\(r.moments.count) things noticed about the engine in flight"
    }

    /// Which flight the banner is about. One that was cut off can be days old, and then it needs its day.
    static func which(_ r: EngineFlightReport, now: Date = Date()) -> String {
        let day = Calendar.current.isDate(r.start, inSameDayAs: now) ? "" : r.start.formatted(.dateTime.month(.abbreviated).day()) + ", "
        return "\(r.title), \(day)\(flight(r))."
    }

    static func flight(_ r: EngineFlightReport, isUnderWay: Bool = false) -> String {
        if let end = r.end { return "\(time(r.start)) to \(time(end)), \(minutes(end.timeIntervalSince(r.start)))" }
        return isUnderWay ? "Since \(time(r.start)), still flying" : "\(time(r.start)) to about \(time(r.through)), then the app was closed"
    }

    /// "Nothing noticed" would be true of these, and would read like praise: the engine was hardly heard, or never compared.
    private static func isHardlyHeard(_ r: EngineFlightReport) -> Bool { r.heard * 2 < r.looks }
    private static func isNeverCompared(_ r: EngineFlightReport) -> Bool { r.compared == 0 && !isHardlyHeard(r) }

    /// How much of the flight was really compared. Without this, an empty list looks like praise.
    static func coverage(_ r: EngineFlightReport) -> String {
        guard r.looks > 0 else { return "The engine was not listened to." }
        if isHardlyHeard(r) {
            return "The engine was heard in only \(r.heard) of \(r.looks) looks at the sound. Check the engine details, or put the device somewhere else."
        }
        let share = r.heard * 4 < r.looks * 3 ? " The engine was heard in \(r.heard) of \(r.looks) looks." : ""
        guard r.compared > 0 else { return "The sound was never compared. That takes some minutes of listening at a steady RPM." + share }
        return "Compared with earlier in the flight \(r.compared) time\(r.compared == 1 ? "" : "s"), 8 seconds of sound each." + share
    }

    /// When nothing listened, and why. The longest ones, in the order of the flight.
    static func gaps(_ r: EngineFlightReport) -> [String] {
        let shown = Set(r.gaps.sorted { $0.seconds > $1.seconds }.prefix(mostGaps).map(\.at))
        let lines = r.gaps.filter { shown.contains($0.at) }.map { g in
            "Not listened to from \(time(r.start.addingTimeInterval(g.at))), for \(minutes(g.seconds))" + (g.why.map { ": " + was($0) } ?? "") + "."
        }
        let more = r.gaps.count - lines.count
        return lines + (more > 0 ? ["And \(more) shorter time\(more == 1 ? "" : "s")."] : [])
    }
    private static let mostGaps = 5

    private static func was(_ why: EngineFlightReport.Gap.Why) -> String {
        switch why {
        case .hidden: return "another app was in front, or the device had locked itself"
        case .busy: return "live transcription had the microphone"
        case .lowPower: return "Low Power Mode was on"
        case .hot: return "the device was too hot"
        case .lowBattery: return "the battery was below 20%"
        case .microphone: return "the microphone did not work or kept stopping, or Obelisk was not allowed to use it"
        }
    }

    static let nothingMeans = "Nothing noticed does not mean that the engine is fine."
    static let nothing = "Nothing noticed. That does not mean that the engine is fine."
    static let quietMode = "What it notices is shown after landing."
    static let noWarning = "No warning so far. That does not mean that the engine is fine. What was not sure is shown after landing."

    /// Instead of an empty list. In flight the screens do not say everything (`EngineFlightMonitor.shown`), so they say that.
    static func nothing(_ r: EngineFlightReport, isUnderWay: Bool, _ mode: EngineFlightMode) -> String {
        if isUnderWay { return mode == .notices ? noWarning : quietMode }
        if isHardlyHeard(r) { return "Nothing noticed, but the engine was hardly heard. So this says nothing about it." }
        return isNeverCompared(r) ? "Nothing noticed, but the engine was never compared. So this says nothing about it." : nothing
    }
    static let muted = "Muted for this flight: no warnings."
    static let diskFull = "The last flight could not be saved. Is there room on this device?"

    /// `over`: the flights that are over. What was noticed in the one that is under way is not told here.
    static func count(_ over: [EngineFlightReport], isOneUnderWay: Bool) -> String {
        let empty = over.filter(\.moments.isEmpty), faint = empty.filter(isHardlyHeard).count, blank = empty.filter(isNeverCompared).count
        let n = over.count - empty.count
        let all = "\(over.count) flight\(over.count == 1 ? "" : "s")"
            + (n > 0 ? ", something noticed in \(n)" : empty.count > faint + blank ? ", nothing noticed" : "")
            + (faint == 0 ? "" : ", engine hardly heard in \(faint)") + (blank == 0 ? "" : ", not compared in \(blank)")
        guard isOneUnderWay else { return all }
        return over.isEmpty ? "1 flight, under way" : all + ". One more is under way."
    }

    /// `mode`: for the flight that is under way.
    static func row(_ r: EngineFlightReport, isUnderWay: Bool = false, _ mode: EngineFlightMode = .notices) -> String {
        let n = r.moments.count
        return flight(r, isUnderWay: isUnderWay) + ". " + (n > 1 ? "\(n) things noticed." : n == 1 ? headline(r.moments[0]) + "."
            : isUnderWay ? (mode == .notices ? "No warning so far." : quietMode)
            : isHardlyHeard(r) ? "The engine was hardly heard." : isNeverCompared(r) ? "The engine was not compared." : "Nothing noticed.")
    }

    // MARK: while it listens

    static func stage(_ s: EngineFlightWatch.Stage) -> String {
        switch s {
        case .settling: return "The first 2 minutes are not compared."
        case .learning: return "Learning how the engine sounds at this RPM. Until then it notices less."
        case .comparing: return "Comparing the engine with earlier in this flight."
        case .suspicious: return "Listening more closely."
        case .restless: return "RPM is moving too much to compare the sound."
        case .quiet: return "The engine is much quieter than before. That is not compared."
        case .unheard: return "The engine cannot be heard well enough here. Put the device somewhere else. After landing, check the engine details."
        }
    }

    /// What it does in this flight, or why it does nothing.
    static func now(_ s: EngineFlightWatch.Stage, _ status: EngineListener.Status) -> String {
        switch status {
        case .paused, .unavailable: return status.pilotText(listening: "") + " Nothing is compared now."
        case .off, .listening, .waiting: return stage(s)
        }
    }

    /// The banner when nobody must take its silence for good news, and why.
    static func headline(_ s: EngineFlightMonitor.Silence) -> String { s == .unheard ? "Cannot hear the engine" : "Not listening to the engine" }
    static func reason(_ s: EngineFlightMonitor.Silence) -> String {
        switch s {
        case .deaf(let why): return deafness(why)
        case .unheard: return "Put the device somewhere else, out of the wind. After landing, check the engine details."
        case .noAirplane: return noAirplane
        case .undescribed: return "This airplane has no engine details. After landing, you can add them in Settings, under Aircraft."
        case .helicopter: return "Not in a helicopter: it knows only the engines of airplanes."
        case .twin: return twin
        }
    }

    /// The same on the card, after the name of the airplane. Nobody has to hurry there.
    static func obstacle(_ s: EngineFlightMonitor.Silence) -> String {
        switch s {
        case .undescribed: return "nobody has described its engine yet. You can do that in the list above, under \u{201C}Engine & prop\u{201D}."
        case .helicopter: return "it does not listen in a helicopter."
        case .deaf, .unheard, .noAirplane, .twin: return "it does not listen in flight."
        }
    }

    private static func deafness(_ why: EngineFlightReport.Gap.Why) -> String {
        switch why {
        case .hidden: return "Obelisk was not on the screen."
        case .busy: return "Live transcription has the microphone."
        case .lowPower: return "Low Power Mode is on."
        case .hot: return "The device is too hot. Put it in the shade."
        case .lowBattery: return "The battery is below 20%. Connect a charger."
        case .microphone: return "The microphone does not work or keeps stopping, or Obelisk is not allowed to use it."
        }
    }

    // MARK: the switch

    static func title(_ m: EngineFlightMode) -> String {
        switch m {
        case .off: return "Off"
        case .list: return "List after landing"
        case .notices: return "Warn me in flight"
        }
    }

    static func about(_ m: EngineFlightMode) -> String {
        switch m {
        case .off: return "In flight it listens only while the sound screen is open."
        case .list: return "It listens in flight and says nothing. After landing, a list shows what it noticed."
        case .notices:
            return "When the engine sounds different from earlier in the same flight, a banner says so, with one soft sound. In silent mode or under a "
                + "headset you may not hear it, so look at the screen now and then."
        }
    }

    /// What a pilot has to know before counting on it. `isTest`: nobody has tried this version on an engine yet.
    static func bounds(isTest: Bool) -> String {
        "It compares the engine only with itself, earlier in the same flight: what was wrong in the first 5 minutes or so sounds normal to it. "
            + "After each new RPM or move of the device it needs 2 to 4 minutes again. Below 700 feet above the ground a warning can wait up to "
            + "2 minutes." + (isTest ? " So far it was tried only on simulated engines, and never on a real one." : "")
    }

    /// `keepsNumbers`: a test build writes a log of each flight.
    static func conditions(keepsNumbers: Bool) -> String {
        "It listens only while Obelisk is on the screen: about a quarter of the time in steady cruise, and most of the time after each change of RPM, so "
            + "the orange dot of the microphone comes and goes. On a charger the screen stays on by itself. On battery, set Auto-Lock to Never in the "
            + "Settings app, or the device locks itself and nothing listens. Live transcription and this cannot run together: both need the microphone. "
            + "No sound is recorded, and nothing is sent. The numbers of the last \(EngineFlightStore.most) flights stay on this device"
            + (keepsNumbers ? ", and this test version keeps a longer log of each flight under Recordings, for you to share or delete. " : ". ") + limits
    }

    static let noMicrophone = "It cannot listen: Obelisk is not allowed to use the microphone. You can allow it in the Settings app."
    static let noAirplane = "No airplane is filed, so it does not know which engine this is. When you have time, file a flight with the airplane that you fly."
    static let beginsByItself = "it begins by itself once you are in the air."
    static let noSpeed = "It needs GPS speed for that, and there is none now."
    static let twin = "Not on a twin: two engines sound like one, and in simulated flights it hardly ever noticed that a cylinder had stopped."
    static let radial = "On a radial it notices only uneven running, and RPM that slips or keeps dropping."
    static let radialGoverned = "On this engine it notices only uneven running, and RPM that keeps swinging."
    static let governed = "With a constant-speed prop it cannot hear a loss of power, because the governor holds RPM. Watch "
    /// In simulated flights it told of ice when RPM was down by 6% or more, and half of the time by 11%. Of the redline that is a little less.
    static func ice(_ engine: PowerplantSpec) -> String {
        func rpm(_ share: Double) -> Int { Int((Double(engine.rpmMax) * share / 50).rounded()) * 50 }
        return "It notices slow carburetor ice late or never: RPM is then down by \(rpm(0.055)) or more, often by \(rpm(0.11)). "
            + "Use carburetor heat as your POH says, and do not wait for a warning."
    }
    static let iceGoverned = "It notices carburetor ice only when the engine runs rough. Use carburetor heat as your POH says, and do not wait for a warning."

    /// Why it would not begin now.
    static func obstacle(_ why: ListenerPowerPolicy.PauseReason) -> String {
        switch why {
        case .lowPowerMode: return "it will not listen while Low Power Mode is on."
        case .hot: return "it will not listen while the device is too hot. Put it in the shade."
        case .lowBattery: return "it will not listen while the battery is below 20%. Charge the device."
        }
    }

    /// What it cannot do on this engine, or why it does nothing there. nil: nothing special.
    static func special(_ engine: PowerplantSpec) -> String? {
        if engine.engineCount > 1 { return twin }
        let isGoverned = engine.propeller == .constantSpeed
        let all = [engine.isRadial ? (isGoverned ? radialGoverned : radial) : nil,
                   isGoverned ? governed + (engine.ignition == .diesel ? "airspeed, load and fuel flow." : "airspeed, manifold pressure and fuel flow, and EGT and CHT if you "
                                            + "have them.") : nil,
                   hasCarburetor(engine) ? (isGoverned ? iceGoverned : ice(engine)) : nil].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }

    // MARK: numbers

    static func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

    /// "40 seconds", "7 minutes", "1 h 12 min"
    static func minutes(_ seconds: Double) -> String {
        let s = max(0, seconds.isFinite ? seconds : 0), m = Int((s / 60).rounded())
        if s < 90 { return "\(Int(s.rounded())) second\(Int(s.rounded()) == 1 ? "" : "s")" }
        return m < 60 ? "\(m) minutes" : "\(m / 60) h \(m % 60) min"
    }
}
