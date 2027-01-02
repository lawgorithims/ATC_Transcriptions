import Foundation

/// What the pilot does next in a mag check: one sentence, and which button to tap. Worked out from what the
/// listener knows, apart from the screen, so that tests can read every sentence.
///
/// The sentences name the switch position and the button apart, because the listener hears neither: it goes
/// by the tap, and the pilot turns the switch. They never say "hold": the throttle, the switch and a button can all be
/// held. And no number in them changes while the pilot reads: the live RPM is below.
struct MagCheckGuide: Equatable {
    typealias Position = MagCheckAssist.Position

    var position: Position?
    /// The selected position is read.
    var isRead = false
    var wait: MagCheckAssist.Wait?
    var restart: EngineListener.MagRestart?
    /// The mag that has to be read again, because RPM was not the same after it.
    var again: Position?
    /// The last mag that was left before it was read. The listener does not know why: the engine may have quit on it. `.both` when it
    /// does not know which mag that was.
    var unfinished: Position?
    /// BOTH is read, and the engine may have quit since then, before a mag was tapped.
    var mayHaveQuit = false
    /// The engine has not been heard for a while.
    var isUnheard = false
    /// The selected mag has not been read for a while.
    var isOverdue = false
    /// By position, crankshaft RPM.
    var rpm: [Int?] = [nil, nil, nil]
    /// What a new BOTH has to match.
    var lastBoth: Int?
    /// RPM heard now; nil while the engine is not found.
    var now: Int?
    var engine = PowerplantSpec()

    // MARK: words

    static func name(_ p: Position) -> String {
        switch p {
        case .both: return "BOTH"
        case .left: return "LEFT"
        case .right: return "RIGHT"
        }
    }

    var text: String {
        guard let position else { return start }
        if isRead || mayHaveQuit { return read(position) }
        let name = MagCheckGuide.name(position)
        if isStuck {
            return "\(name) could not be read. " + (isLost ? backToBoth : "Turn the switch back to BOTH, then tap BOTH. If this happens again, go by your tach.")
        }
        switch isLost ? nil : wait {
        case nil:
            guard now == nil else { return "Reading \(name). Leave everything as it is." }
            return isLost ? "Engine not heard. If it is running, wait until nobody talks, uncover the microphone, or move the device "
                + "out of the wind." : "Listening for the engine…"
        case .tooLow:
            return "RPM is too low for a run-up. Set run-up RPM, then wait for the check mark."
        case .notBack:
            return "RPM is not back at \(lastBoth.map(String.init) ?? "what it was"). If the switch is not on BOTH, turn it there and "
                + "wait. If it is on BOTH, the throttle moved: tighten its friction lock, then tap BOTH again."
        case .fell:
            return "RPM dropped. If you turned the switch" + (unread.count == 1 ? " to \(unread[0]), tap \(unread[0]) now." : ", tap LEFT or RIGHT to match it.")
                + " If not, set run-up RPM again."
        case .noDrop:
            return "Little or no drop so far. If the switch is on \(name), wait 5 more seconds. If not, turn it to \(name), then tap "
                + "\(name) again."
        case .crossed:
            return "\(MagCheckGuide.name(MagCheckGuide.other(position))) was not finished, so \(name) takes about 10 seconds. Wait for the "
                + "check mark."
        case .fellLate:
            return "RPM dropped only now. Make sure that the switch is on \(name), then tap \(name) again."
        case .leftEarly:
            return "RPM came back up before \(name) was read. If the engine quit, stop the check: \(name) does not fire, or the switch was on "
                + "OFF. Find out which before flight. If you only turned back early, turn the switch to \(name), tap \(name) again, and wait "
                + "for the check mark."
        }
    }

    private var start: String {
        let steps = "Turn the switch to BOTH, set run-up RPM, then tap BOTH."
        switch restart {
        case .interrupted: return "The sound was interrupted, so the check starts over. " + steps
        case .rpmChanged:
            return "RPM changed, so BOTH is needed again. " + steps
                // A Rotax 915 may: its manual allows 250 RPM up or down.
                + (engine.ignition == .electronic ? " If RPM went up by itself when one ignition was off, this check cannot measure it: go by your tach "
                    + "and the manual." : "")
        case .notHeard:
            return "The engine was not heard for a while, so BOTH is needed again. " + ifStopped + "If it is running, turn the switch to BOTH, set run-up "
                + "RPM, then tap BOTH."
        case .fellFar:
            return fellFar + ifStopped + "If only the throttle was closed, turn the switch to BOTH, set run-up RPM, then tap BOTH."
        case nil: return steps
        }
    }

    private var fellFar: String {
        "RPM fell very far on \(suspect ?? "one mag"). If the engine quit or nearly quit, stop the check: that mag does not fire as it should, or the "
            + "switch was on OFF. Find out which before flight. "
    }

    private func read(_ p: Position) -> String {
        let name = MagCheckGuide.name(p)
        guard p == .both else {
            return (isNoDrop ? "No drop on \(name). " : "\(name) read. ") + (isLost ? backToBoth : "Turn the switch back to BOTH, then tap BOTH.")
        }
        let turn = unread.count == 1 ? "turn the switch to \(unread[0]), then tap \(unread[0])."
            : "turn the switch to LEFT and tap LEFT, or to RIGHT and tap RIGHT."
        let first = again.map(MagCheckGuide.name).map { "RPM on BOTH was not the same as before \($0), so \($0) has to be read again. " }
            ?? "BOTH read. "
        guard let quitOn else { return first + turn.prefix(1).uppercased() + turn.dropFirst() }
        let stop = "quit on \(quitOn), stop the check: that mag does not fire, or the switch was on OFF. "
        let rough = "If it only ran rough, a plug can be fouled: go by your POH. "
        // The engine was quiet, and now nothing is heard: before anything else the pilot reads what to do with a stopped one.
        if mayHaveQuit && isLost { return "Engine not heard. If it " + stop + ifStopped + "If it runs well, " + turn }
        return (isRead ? first : wait == .fell ? "RPM dropped. " : "") + "If the engine " + stop + rough + "If neither, " + turn
    }

    /// In the air it is the other way round, and nobody may read here that the ignition goes off.
    private var ifStopped: String { "If it has stopped on the ground, turn the switch to OFF. " }

    /// With a stopped engine BOTH would only make the prop live. In the air it is the other way round, and nobody may read here that
    /// the ignition goes off.
    private var backToBoth: String {
        "If the engine is running, turn the switch back to BOTH, then tap BOTH. If it has stopped on the ground, turn the switch to OFF."
    }

    /// The selected mag does not get read. Nobody should wait for that with the switch on it, or do something about the sound there:
    /// the plugs of the other mag do not fire meanwhile.
    private var isStuck: Bool { !isRead && !isTapNeeded && (isOverdue || (isLost && position != .both)) }

    /// The mag that the pilot turned back from, and nobody asked for that. It can have a reading from before.
    private var quitOn: String? { mayHaveQuit || unfinished != nil ? suspect ?? "a mag" : nil }

    /// The mag on which the engine quit, if it did; nil when it can be either.
    private var suspect: String? {
        guard mayHaveQuit || unfinished == .both else { return unfinished.map(MagCheckGuide.name) }
        return unread.count == 1 ? unread[0] : nil
    }

    private var unread: [String] { [Position.left, .right].filter(isUnread).map(MagCheckGuide.name) }

    /// Nobody knows what the engine does now, so no older reason counts. One that asks for a tap does: it still helps.
    private var isLost: Bool { isUnheard && now == nil && (wait != .fell || mayHaveQuit) && !isTapNeeded }

    private static func other(_ mag: Position) -> Position { mag == .left ? .right : .left }

    /// The tach is the check on the engine details. With the wrong blades or gearing the listener finds a
    /// wrong RPM, is just as sure of it, and gets the drops wrong too. The number is on the button. Only the prop's RPM is not, which some
    /// tachs of geared engines show.
    var tachNote: String? {
        guard position == .both, isRead, isUnread(.left), isUnread(.right), let both = rpm[Position.both.rawValue] else { return nil }
        return "Compare with your tach" + (engine.gearRatio == 1 ? "" : ": \(MagCheckWords.engineRPM(Double(both), engine.gearRatio))")
            + ". More than 100 RPM apart? Set run-up RPM, then tap BOTH again. If it stays apart, check the engine details. If they are right, Obelisk "
            + "misreads this engine: go by your tach, because the drops here do not count."
    }

    /// Another place for the device changes how everything sounds. Each mag is compared with the BOTH before it, so while the switch is on
    /// BOTH a tap on BOTH puts that right, and later nothing does: in simulation (2026-12-30) up to every third healthy engine was then
    /// said to have a fouled plug.
    var canMoveDevice: Bool { (position ?? .both) == .both && wait != .fell && !mayHaveQuit }

    /// While the microphone is off: `why`. The switch can be on one mag then, and that comes first.
    func whileNotListening(_ why: String) -> String {
        guard let restart else { return why }
        return (restart == .fellFar ? fellFar : "If the engine is running, make sure that the switch is on BOTH. ") + ifStopped + why
    }

    /// Something is not as it should be. RPM that fell on BOTH is: the switch was turned, and the tap comes next.
    var needsAttention: Bool {
        guard position != nil else { return restart != nil }
        if isRead || mayHaveQuit { return position == .both ? again != nil || quitOn != nil : isNoDrop || isLost }
        return isLost || isStuck || (wait != nil && wait != .fell && wait != .crossed)
    }

    /// The selected mag is read, and it is as fast as BOTH, where that means something. The result says what.
    private var isNoDrop: Bool {
        guard let p = position, p != .both, isRead, let both = rpm[Position.both.rawValue], let mag = rpm[p.rawValue] else { return false }
        return Double(both - mag) < MagCheckAssist.minDrop(engine) && MagCheckAssist.judgesNoDrop(engine)
    }

    // MARK: buttons

    /// The button to tap next, once the switch is where the sentence says.
    func isNext(_ p: Position) -> Bool {
        guard let position else { return p == .both }
        if (isRead && position != .both) || isStuck { return p == .both }
        if isRead || wait == .fell { return p != .both && isUnread(p) }
        return p == position && isTapNeeded
    }

    /// The line under the button's name.
    func label(_ p: Position) -> String {
        if p == position && !isRead && wait != .fell { return isTapNeeded ? "tap again" : isStuck ? "not read" : "reading…" }
        return rpm[p.rawValue].map { "✓ \($0)" } ?? "—"
    }

    /// Only another tap on the same mag gets it read (`MagCheckAssist`, rule 3).
    private var isTapNeeded: Bool { wait == .fellLate || wait == .leftEarly }

    private func isUnread(_ p: Position) -> Bool { rpm[p.rawValue] == nil }
}

extension EngineListener.Status {
    /// One line a pilot can act on. `listening` is the caller's text for the normal case.
    func pilotText(listening: String) -> String {
        switch self {
        case .off: return "Not listening."
        case .listening: return listening
        case .waiting: return "The microphone is off."
        case .paused(.lowPowerMode): return "Paused: Low Power Mode is on."
        case .paused(.hot): return "Paused: the device is too hot. Put it in the shade."
        case .paused(.lowBattery): return "Paused: battery below 20%. Charge the device."
        case .unavailable(let why): return why
        }
    }
}

extension MagCheckGuide {
    @MainActor
    init(_ l: EngineListener, _ engine: PowerplantSpec) {
        let r = l.latest
        let isFound = (r?.isMeasured ?? false) && (r?.confidence ?? 0) >= EngineWindowState.minConfidence
        self.init(position: l.magPosition, isRead: l.magHeld, wait: l.magWait, restart: l.magRestart, again: l.magAgain,
                  unfinished: l.magUnfinished, mayHaveQuit: l.magMayHaveQuit, isUnheard: l.isEngineUnheard, isOverdue: l.isMagOverdue,
                  rpm: l.magRPM, lastBoth: l.magLastBoth, now: isFound ? r.map { Int($0.rpm.rounded()) } : nil, engine: engine)
    }

    /// The sentence below the buttons: what to do next, or why nothing is heard.
    func sentence(_ status: EngineListener.Status) -> (text: String, isWarning: Bool) {
        status == .listening ? (text, needsAttention) : (whileNotListening(status.pilotText(listening: text)), true)
    }

    /// The sound page can be opened during a check and then covers it, but the check goes on. So its sentence is at the top of that page
    /// too: nobody should wait with the switch on one mag and not see that it has to go back. nil when the check asks for nothing there:
    /// before its first tap, and once the last BOTH is read.
    @MainActor
    static func onTheSoundPage(_ l: EngineListener, _ engine: PowerplantSpec) -> (text: String, isWarning: Bool)? {
        guard l.isCheckingMags else { return nil }
        if let s = l.magSummary { return s.isConfirmed ? nil : (MagCheckWords.switchNow(s), true) }
        return l.magPosition == nil && l.magRestart == nil ? nil : MagCheckGuide(l, engine).sentence(l.status)
    }
}

/// What the result says, and what the words under it are. Apart from the screen for the same reason.
enum MagCheckWords {
    /// Under a result without a finding. From 1,199 simulated checks with a dead plug in normal wind (2026-12-30): 47% were found.
    static let missed = "No rough mag was heard. In simulated wind, this missed about half of the dead plugs."

    /// Only where the device can be moved (`MagCheckGuide.canMoveDevice`).
    static let tooLoud = "Very loud here: RPM can still be read, but not which mag runs rougher. Move the device "
        + "away from the noise, for example off the glareshield, then tap BOTH."
    static let notCompared = "Too loud to compare how the mags sound, so only the RPM was checked. To compare them, move the device "
        + "away from the noise, for example off the glareshield, then tap Start over."
    static let place = "Put the device in its mount or lay it down, and leave it there until the result shows. In the hand, or in another place "
        + "halfway, it can make a good mag look rough."

    private static let moved = "If the device was moved or in the hand, that can look the same: put it down and run the check again."

    static func isRougher(_ pos: MagCheckAssist.Position, _ s: MagCheckAssist.Summary) -> Bool {
        s.findings.contains {
            switch $0 {
            case .rougherOn(let q, _): return q == pos
            case .bothRougher: return pos != .both
            case .dropExceeds, .differenceExceeds, .noDrop: return false
            }
        }
    }

    static func isDropOut(_ pos: MagCheckAssist.Position, _ s: MagCheckAssist.Summary) -> Bool {
        s.findings.contains {
            switch $0 {
            case .dropExceeds(let q, _), .noDrop(let q): return q == pos
            case .differenceExceeds, .rougherOn, .bothRougher: return false
            }
        }
    }

    static func isDifferenceOut(_ s: MagCheckAssist.Summary) -> Bool {
        s.findings.contains { if case .differenceExceeds = $0 { return true }; return false }
    }

    static func rise(_ c: MagCheckAssist.Comb, _ pos: MagCheckAssist.Position) -> String {
        guard pos != .both else { return "reference" }
        let d = c.riseDB[pos.rawValue]
        return d.isFinite ? String(format: "%+.1f dB", d == 0 ? 0 : d) : "—"       // never "-0.0"
    }

    static func against(_ c: MagCheckAssist.Comb) -> String { c.isBothRougher ? "BOTH" : "BOTH and the other mag" }

    static func combNote(_ c: MagCheckAssist.Comb) -> String {
        let limit = c.isBothRougher ? MagCheckAssist.bothRiseDB : MagCheckAssist.roughnessRiseDB
        return "Each panel is the average of the seconds in that position. Gray bars are firing tones; colored bars sit "
            + "between them, low tones on the left. The small marks are the same tones on BOTH. A plug that does not "
            + "fire lifts the low colored bars. The number is by how much they stand above \(against(c)). A healthy mag stays at "
            + String(format: "%.1f dB or less, but so can a fouled one when wind, prop wash or the microphone hides ", limit)
            + "the low tones."
    }

    static func rpm(_ v: Double) -> String { v.isFinite ? String(Int(v.rounded())) : "—" }

    /// The listener hears the crankshaft, and the tachs of some geared engines show the prop.
    static func engineRPM(_ v: Double, _ gearRatio: Double) -> String {
        gearRatio == 1 ? "\(rpm(v)) RPM" : "\(rpm(v)) RPM at the crankshaft, \(rpm(v * gearRatio)) at the prop"
    }

    static func drop(_ r: MagCheckAssist.MagReading) -> String {
        "\(rpm(r.both)) to \(rpm(r.rpm)), " + (r.drop < 0 ? "up \(rpm(-r.drop)) RPM" : "drop \(rpm(r.drop)) RPM")
    }

    /// The same at the prop, which some tachs of geared engines show; nil on direct drive.
    static func propDrop(_ r: MagCheckAssist.MagReading, _ gearRatio: Double) -> String? {
        gearRatio == 1 ? nil : "at the prop: " + drop(atProp(r, gearRatio))
    }

    static func propDifference(_ s: MagCheckAssist.Summary, _ gearRatio: Double) -> String? {
        gearRatio == 1 ? nil : "at the prop: \(rpm(abs(atProp(s.left, gearRatio).drop - atProp(s.right, gearRatio).drop))) RPM"
    }

    /// In whole RPM, so that the numbers on the screen add up here too.
    private static func atProp(_ r: MagCheckAssist.MagReading, _ gearRatio: Double) -> MagCheckAssist.MagReading {
        .init(both: (r.both * gearRatio).rounded(), rpm: (r.rpm * gearRatio).rounded())
    }

    /// Something was found, or the last mag has to be read again. There is no green: only the POH of the airplane knows what is good enough, and
    /// a check mark beside a drop of 150 RPM would pass an engine that is allowed 75.
    static func isWarning(_ s: MagCheckAssist.Summary) -> Bool {
        if case .differs = s.closing { return true }
        return !s.findings.isEmpty
    }

    static func symbol(_ s: MagCheckAssist.Summary) -> String { isWarning(s) ? "exclamationmark.triangle" : "info.circle" }

    static func verdict(_ s: MagCheckAssist.Summary) -> String {
        guard s.findings.isEmpty else { return "Find out why before you fly" }
        if case .differs = s.closing { return "Check \(MagCheckGuide.name(s.last)) again" }
        return "Compare the drops with your POH"
    }

    /// The first line of the result. The last BOTH was tapped or heard, but nobody saw the switch.
    static func switchLine(_ s: MagCheckAssist.Summary, isTwin: Bool) -> String {
        if case .differs = s.closing { return switchNow(s) }
        return switchNow(s) + " To check \(isTwin ? "the other engine" : "again"), tap Start over."
    }

    /// Where the switch belongs after a check.
    static func switchNow(_ s: MagCheckAssist.Summary) -> String {
        if case .differs = s.closing { return "Look at the switch: is it on BOTH?" }
        return s.isConfirmed ? "Make sure that the switch is on BOTH."
            : "If the engine is running, make sure that the switch is on BOTH. If it has stopped on the ground, turn the switch to OFF."
    }

    /// What it means that no BOTH confirmed the last mag; nil when one did.
    static func closingNote(_ s: MagCheckAssist.Summary, _ gearRatio: Double) -> String? {
        let name = MagCheckGuide.name(s.last)
        switch s.closing {
        case .back: return nil
        case .notHeard:
            return "BOTH was not read after \(name). If your tach came back to where it was before \(name), the drop on \(name) counts. "
                + "If not, or if you did not look, run the check again."
        case .differs(let after):
            return "BOTH was \(engineRPM(s.lastReading.both, gearRatio)) before \(name) and \(engineRPM(after, gearRatio)) after it, so the "
                + "drop on \(name) does not count. The switch was still on a mag, or the throttle moved. Run the check again."
        }
    }

    /// For the log of a recording.
    static func brief(_ f: MagCheckAssist.Finding) -> String {
        func dB(_ v: Double) -> String { String(format: "%.1f dB", v) }
        switch f {
        case .dropExceeds(let p, let rpm): return "\(p) drops \(Int(rpm)) RPM"
        case .differenceExceeds(let rpm): return "\(Int(rpm)) RPM apart"
        case .noDrop(let p): return "no drop on \(p)"
        case .rougherOn(let p, let rise): return "\(p) rougher by \(dB(rise))"
        case .bothRougher(let rise): return "each mag rougher by \(dB(rise))"
        }
    }

    /// One text for each finding. No drop on either mag is most often a switch that was not turned, and gets one text of its own.
    static func explanations(_ s: MagCheckAssist.Summary) -> [String] {
        (misread(s).map { [$0] } ?? []) + eachFinding(s)
    }

    /// One bad mag can cost a third of RPM. When both do, the sound of BOTH was most likely taken for 1.5 times its RPM, and when one does, it
    /// can have been. The range for BOTH keeps nearly all of that out (`MagCheckAssist.sixTop`), but on an airplane that does it, it can come
    /// back in every check.
    private static func misread(_ s: MagCheckAssist.Summary) -> String? {
        let isLeft = s.left.drop > 0.28 * s.left.both, isRight = s.right.drop > 0.28 * s.right.both
        guard isLeft || isRight else { return nil }
        return (isLeft && isRight ? "Both mags seem to lose about a third of RPM, which hardly ever happens. "
                : "\(isLeft ? "LEFT" : "RIGHT") seems to lose about a third of RPM. A mag that hardly fires can do that. But first: ")
            + "Did your tach show \(engineRPM(isLeft ? s.left.both : s.right.both, s.engine.gearRatio)) on BOTH? If not, Obelisk misread the sound, and "
            + "this result does not count: go by your tach."
    }

    private static func eachFinding(_ s: MagCheckAssist.Summary) -> [String] {
        let dead = s.findings.filter { if case .noDrop = $0 { return true }; return false }
        guard dead.count == 2 else { return s.findings.map { explain($0, s) } }
        return ["No drop on LEFT or RIGHT. Was the switch turned? Run the check again and watch your tach. If it does not drop either, "
                + "have the switch and its wiring checked before flight, and treat the prop as live even with the key off."]
            + s.findings.filter { !dead.contains($0) }.map { explain($0, s) }
    }

    static func limitsNote(_ s: MagCheckAssist.Summary) -> String? {
        guard let limits = s.limits else {
            let geared = s.engine.gearRatio != 1, isRadial = s.engine.isRadial && !geared
            return (geared ? "Geared engines have limits of their own" : isRadial ? "Radials have limits of their own" : "With electronic ignition other limits count")
                + ", so the drops are not judged here. Compare them with your POH" + (geared || isRadial ? ", " : " or the manual of the ignition, ")
                + "in the RPM that your tach shows."
        }
        return isWarning(s) ? nil : "They are within Lycoming's \(rpm(limits.maxDropRPM)) RPM drop and \(rpm(limits.maxDifferenceRPM)) RPM difference"
            + (s.isConfirmed ? "" : ", if the throttle did not move") + ". Many POHs allow less: 75 to 150 RPM."
    }

    /// What a drop can mean that is no finding, and is less than `minDropRPM` at the prop: with electronic ignition
    /// (`MagCheckAssist.judgesNoDrop`), and with gearing (`MagCheckAssist.mostGearing`). nil when there is nothing to say. A drop that
    /// BOTH after it did not confirm means nothing.
    static func noDropNote(_ s: MagCheckAssist.Summary) -> String? {
        var hasMoved = false
        if case .differs = s.closing { hasMoved = true }
        let small = (MagCheckAssist.minDropRPM / s.engine.gearRatio).rounded()
        let least = MagCheckAssist.judgesNoDrop(s.engine) ? MagCheckAssist.minDrop(s.engine) : -.infinity
        let on = [(MagCheckAssist.Position.left, s.left), (.right, s.right)]
            .filter { $0.1.drop < small && $0.1.drop >= least && !(hasMoved && $0.0 == s.last) }.map { MagCheckGuide.name($0.0) }.joined(separator: " and on ")
        guard !on.isEmpty else { return nil }
        if MagCheckAssist.judgesNoDrop(s.engine) {
            return "Very small drop with the switch on \(on). If it is usually larger on this engine, run the check again: in gusts a mag that stays "
                + "live can look like this."
        }
        return "Little or no drop with the switch on \(on). With electronic ignition "
            + "that can be normal, but an ignition that stays live when it is switched off looks the same. Its manual says how to check for that. "
            + "Until you know, treat the prop as live even with the key off."
    }

    static let twinSound = "On a twin only the RPM is compared, not how the mags sound: the tones of the other engine get in between."

    static func explain(_ f: MagCheckAssist.Finding, _ s: MagCheckAssist.Summary) -> String {
        switch f {
        case .dropExceeds(let pos, let drop):
            return "\(MagCheckGuide.name(pos).capitalized) mag drop is \(rpm(drop)) RPM, over Lycoming's \(rpm(s.limits?.maxDropRPM ?? .nan))."
        case .differenceExceeds(let d):
            return "The two mags differ by \(rpm(d)) RPM, over Lycoming's \(rpm(s.limits?.maxDifferenceRPM ?? .nan))."
        case .noDrop(let pos):
            // The switch on LEFT turns the RIGHT mag off, through its P-lead. No drop: it is still firing.
            return "No drop with the switch on \(MagCheckGuide.name(pos)) (less than \(rpm(MagCheckAssist.minDrop(s.engine))) RPM counts as none). "
                + "Run the check again. If there is still no drop, the \(MagCheckGuide.name(pos == .left ? .right : .left)) mag may "
                + "be staying live, which can mean a broken P-lead. Have it checked before flight, and treat the prop as live "
                + "even with the key off."
        case .rougherOn(let pos, let rise):
            return "Rougher on the \(MagCheckGuide.name(pos).lowercased()) mag: its low between-firing tones stand "
                + "\(String(format: "%.1f", rise)) dB above BOTH and the other mag. That pattern fits a fouled "
                + "plug on that mag. " + moved
        case .bothRougher(let rise):
            return "Both mags run rougher than BOTH: their low between-firing tones stand \(String(format: "%.1f", rise)) dB or "
                + "more above it. That pattern fits a fouled plug on each mag. " + moved
        }
    }
}
