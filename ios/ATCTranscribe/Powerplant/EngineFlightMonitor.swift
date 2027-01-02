import Foundation

/// What the pilot wants from listening in flight.
enum EngineFlightMode: String, CaseIterable, Identifiable {
    case off
    /// It listens and says nothing before the landing.
    case list
    /// It says so in flight when the engine sounds different.
    case notices
    var id: String { rawValue }
}

/// Listening in flight, all of it but the microphone: it knows when a flight begins and ends, gives the sound to the watch of this
/// airplane (`EngineFlightWatch`), has what the screens show, and writes a report of each flight.
///
/// The listener calls `follow` on each of its ticks, and `hear` with the sound that came. A flight begins and ends by speed and height
/// (`FlightGate`). Another airplane, or other engine details, begin a new report.
///
/// A notice stays until the pilot has read it, also when they were away from the app for a while or iOS has ended it. What was noticed in a
/// flight stays unread until they have seen the list. Nothing here ever says that the engine is fine again (`EngineWatch`). And silence must
/// not look like good news: when nothing listens, the report says from when to when and why (`EngineSilence`), and the banner says it in flight,
/// also when the engine cannot be heard, or the airplane is not known. One case has no banner: a flight without GPS speed is given up after a
/// while (`lostAfter`), because an iPad at home looks the same. Listening begins again by itself once a speed is known.
///
/// CODING STANDARD: Power of Ten. What grows is bounded: `mostMoments` and `mostGaps` in a report, `EngineFlightStore.most` reports and as many
/// earlier parts of a flight, `mostAccepted` airplanes.
@MainActor
final class EngineFlightMonitor: ObservableObject {
    /// Why the pilot must not take its silence for good news.
    enum Silence: Hashable {
        /// Nothing has listened for a while.
        case deaf(EngineFlightReport.Gap.Why)
        /// It listens, and for some minutes it has not found the engine in what it hears.
        case unheard
        /// In flight, and nobody knows with which airplane.
        case noAirplane
        /// Nobody can listen to the engine of this airplane (`obstacle`).
        case undescribed, helicopter, twin
    }

    /// What the banner shows.
    enum Banner: Equatable {
        case notice(EngineMoment)
        /// The flight is over, and something was noticed in it.
        case landed(EngineFlightReport)
        case silent(Silence)
    }

    static let modeKey = "atc.engineListener.flight", acceptedKey = "atc.engineListener.flight.accepted", unwatchedKey = "atc.engineListener.flight.unwatched"
    /// Below this height, feet, the runway comes first, and a notice waits, but never for longer than this. From there an approach takes less.
    /// And the height can read far too low for many minutes: it is measured from the highest ground nearby, and in a valley that is a slope.
    static let quietBelowFt = 700.0, quietEndsFt = 900.0, longestWait = 120.0
    /// So many seconds the microphone is closed for the sound of a notice.
    static let signalLasts = 4.0
    /// So long the microphone stays closed for a sound that nobody makes. Then the watch goes on without it.
    static let longestRoom = 20.0
    static let mostMoments = 40, mostGaps = 40, mostAccepted = 50
    /// A notice takes the place of what was only likely so many seconds before it.
    static let sameThing = 600.0
    /// The list says the same thing once in so many seconds, unless it has become sure.
    static let sameHint = 1_800.0
    /// So many seconds without a look are a gap. The usual pause is 24.
    static let gap = 120.0
    /// The banner says that the engine is not heard when so many more looks were without it than with it, until it is no more than the second number.
    /// That takes 4 to 8 minutes.
    static let mostUnheard = 15, fewUnheard = 9
    /// The pilot has closed the banner about a silence, and then it listened well for so many seconds: the next silence is news again.
    static let newsAgain = 1_800.0
    /// A shorter flight is thrown away when nothing was noticed in it. Seconds.
    static let shortest = 120.0
    /// Without a speed for so many seconds, and with so many more looks without an engine than with one, the flight is over: the device is
    /// in a building, where noise can sound like an engine now and then. Where nothing can listen either, it takes longer. And where a fan
    /// sounds like one all the time, it ends after `lostForGood`. Whoever still flies then begins another as soon as the speed is back.
    static let lostAfter = 600.0, lostLooks = 10, lostUnheard = 3_600.0, lostForGood = 7_200.0
    /// Seconds between two times that the report is written: a crash must not lose the flight.
    static let keepEvery = 600.0
    /// A flight that begins this high, feet, and so soon after the one before was last seen to fly, seconds, is the same one: the pilot was away
    /// from the app. Then Mute stays, and a notice that nobody has read. Any later it is taken for another flight, because a Mute that
    /// ends too early costs one banner, and one that stays on costs every warning.
    static let goesOnFt = 1_000.0, goesOnWithin = 3_600.0
    /// The height can be missing for some seconds after the app comes back. Until then, or for so many seconds, nobody knows which of the two it is.
    static let heightAfter = 60.0

    @Published var mode: EngineFlightMode {
        didSet {
            settings.set(mode.rawValue, forKey: EngineFlightMonitor.modeKey)
            if mode != .notices { unsaid = nil }
            writeNotice()
            showBanner()
        }
    }
    /// What the watch is doing; nil when there is no flight, or no engine that can be watched in one.
    @Published private(set) var stage: EngineFlightWatch.Stage?
    @Published private(set) var banner: Banner?
    /// Of the flight that is under way, and the last ones, newest first.
    @Published private(set) var current: EngineFlightReport?
    @Published private(set) var reports: [EngineFlightReport] = []
    /// The pilot wants no more notices in this flight.
    @Published private(set) var isMuted = false
    /// The last report could not be written.
    @Published private(set) var isDiskFull = false

    private let store: EngineFlightStore
    private let settings: UserDefaults
    /// Only in a test build.
    let log: EngineFlightLog?
    private var gate = FlightGate()
    private var watch: EngineFlightWatch?
    /// Of this flight, also when nobody can listen to it, and after the flight for as long as it can go on. It was filed, or it is only the one that the
    /// hangar has.
    private(set) var aircraft: AircraftProfile?
    private var wasFiled = false
    private var air = FlightConditions()
    /// Seconds on the listener's clock: now, at the start of the flight, when it was last known to be too fast for the ground, at the end of
    /// the last look and of the last one in which the engine was heard, and when the report was last written.
    private var clock = 0.0, startedAt = 0.0, fastAt = 0.0, lookedAt = 0.0, heardAt = 0.0, keptAt = 0.0
    /// The same as `heardAt`, but only while the speed was missing in the air. It can be back only after the landing.
    private var heardBlindAt = 0.0
    /// When the flight was last known to be under way that nobody saw land. It can go on.
    private var endedAt = -Double.infinity
    /// Of the reports that were written already, those that belong to the flight that is under way. No more than the store keeps.
    private var earlier: [EngineFlightReport.ID] = []
    /// When this flight began, also one that nobody watches, and whether it is known yet if it is the one before that goes on.
    private var begunAt = 0.0
    private var isDecided = true
    /// When the pilot last tapped Mute, or took it back.
    private var mutedAt = -Double.infinity
    /// There was no flight yet since the app was started, and no airplane on the ground either.
    private var isFirst = true
    /// Looks without an engine, less those with one: 0 to twice `lostLooks`.
    private var unheard = 0
    private var isUnheard = false
    private var isLow = false, lowSince = 0.0
    /// The last notice, when it came, and whether the pilot has closed it.
    private var noticed: EngineMoment?
    private var noticedAt = 0.0
    private var isClosed = false
    /// Something was noticed in an earlier flight, and the pilot has not read it.
    private var landed: EngineFlightReport?
    private var hasLooked = false
    /// What has kept it from listening since the last look.
    private var silence = EngineSilence()
    /// What the pilot has closed in this flight, and since when it has listened without a gap and heard the engine.
    private var closed = Set<Silence>()
    private var wellSince = 0.0
    /// The airplanes of which the pilot knows that nobody can listen to them.
    private var accepted: [AircraftProfile.ID] = []
    /// What the settings keep of a flight that nobody can listen to, and when that was last written (`rememberUnwatched`).
    private struct Unwatched: Codable { var aircraft: AircraftProfile, at: Date }
    private var rememberedAt = -Double.infinity
    /// A notice that no sound was made for yet, and since when the speaker is free for it.
    private var unsaid: EngineMoment?
    private var roomSince = Double.nan
    /// The speaker is needed until then (`makeRoom`).
    private var roomUntil = -Double.infinity

    init(store: EngineFlightStore = EngineFlightStore(), log: EngineFlightLog? = nil, settings: UserDefaults = .standard) {
        self.store = store
        self.log = log
        self.settings = settings
        mode = settings.string(forKey: EngineFlightMonitor.modeKey).flatMap(EngineFlightMode.init) ?? .off  // p10: alloc-ok once per app
        accepted = (settings.stringArray(forKey: EngineFlightMonitor.acceptedKey) ?? []).compactMap(UUID.init)  // p10: alloc-ok once per app
        assert(current == nil)
    }

    /// A flight is under way, and its engine is being watched.
    var isWatching: Bool { watch != nil }
    /// What flies now, as far as is known, also when nobody can listen to it.
    var flying: AircraftProfile? { gate.isFlying ? aircraft : nil }
    /// The microphone is wanted.
    func isDue(_ now: Double) -> Bool { watch?.isDue(now) ?? false }
    /// Seconds until then.
    func timeToLook(_ now: Double) -> Double { max(0, (watch?.nextLook ?? .infinity) - now) }
    /// The microphone stays closed for so long, because something needs the speaker. Also when the watch begins only now.
    func makeRoom(now: Double) {
        roomUntil = now + EngineFlightMonitor.signalLasts
        watch?.rest(until: roomUntil)
        assert(watch == nil || !isDue(now))
    }
    /// A notice that the pilot should hear about now. Close to the ground it waits like the banner.
    var signal: EngineMoment? { isHeld ? nil : unsaid }
    private var isHeld: Bool { isLow && clock - max(lowSince, noticedAt) < EngineFlightMonitor.longestWait }
    /// On the ground, as far as is known. When the app comes back in flight, nobody knows the speed for some seconds.
    private var isDown: Bool { !gate.isFlying && (gate.isSlow || gate.isBlind) }

    /// The screens show the list of flights: read it from the disk, once.
    func loadReports() {
        guard reports.isEmpty else { return }
        reports = store.load()
        assert(reports.count < 10_000)
    }

    /// The flight that is under way, or a part of it from before the pilot was away from the app. It cannot be deleted: it would be written again.
    func isUnderWay(_ r: EngineFlightReport) -> Bool { r.id == current?.id || (!isDown && earlier.contains(r.id)) }

    /// A flight as the screens show it. What was not sure enough to interrupt the pilot waits for the landing, and in the mode that says
    /// nothing in flight everything does.
    func shown(_ r: EngineFlightReport) -> EngineFlightReport {
        guard isUnderWay(r) else { return r }
        var now = r
        if let current, current.id == r.id { now = withSilence(current, until: clock) }
        if mode == .notices { now.moments.removeAll { !$0.isSure } } else { now.moments.removeAll() }
        assert(now.moments.count <= EngineFlightMonitor.mostMoments)
        return now
    }

    /// The flight of a notice: the one under way, or the one before it when the pilot was away in between.
    func report(with m: EngineMoment) -> EngineFlightReport? {
        if let current, current.moments.contains(where: { $0.id == m.id }) { return current }
        return reports.first { $0.moments.contains { $0.id == m.id } }
    }

    func delete(_ r: EngineFlightReport) {
        guard !isUnderWay(r) else { return }
        if let noticed, report(with: noticed)?.id == r.id { self.noticed = nil; writeNotice() }
        forget(r)
        if landed?.id == r.id { landed = unread() }
        showBanner()
        assert(!reports.contains { $0.id == r.id })
    }

    private func forget(_ r: EngineFlightReport) {
        store.remove(r)
        reports.removeAll { $0.id == r.id }
        assert(reports.count <= EngineFlightStore.most)
    }

    /// It can be an earlier part of the flight that is under way: it waits for the landing like the rest (`showBanner`).
    private func unread() -> EngineFlightReport? { reports.first { $0.isUnread && $0.id != current?.id } }

    // MARK: the pilot

    /// OK on the banner.
    func closeBanner() {
        switch banner {
        case .notice: isClosed = true; unsaid = nil; writeNotice()
        case .landed(let r): read(r)
        case .silent(let why):
            if let aircraft, EngineFlightMonitor.obstacle(to: aircraft) == why {
                accept(aircraft.id, true)
            } else { closed.insert(why) }  // p10: alloc-ok the pilot tapped
        case nil: break
        }
        showBanner()
        assert(unsaid == nil || !isClosed)
    }

    /// Nobody can do anything in flight about an engine that is not described, or about a second one. So the pilot hears of it once for each airplane, and
    /// not in each flight, until it was listened to after all.
    private func accept(_ a: AircraftProfile.ID, _ isOn: Bool) {
        guard accepted.contains(a) != isOn else { return }
        if isOn { accepted.append(a) } else { accepted.removeAll { $0 == a } }  // p10: alloc-ok once per airplane
        if accepted.count > EngineFlightMonitor.mostAccepted { accepted.removeFirst() }
        settings.set(accepted.map(\.uuidString), forKey: EngineFlightMonitor.acceptedKey)  // p10: alloc-ok once per airplane
        assert(accepted.count <= EngineFlightMonitor.mostAccepted)
    }

    /// Why nobody can listen to this airplane in flight. nil: it can be listened to.
    static func obstacle(to a: AircraftProfile) -> Silence? {
        if a.isRotorcraft == true { return .helicopter }
        guard a.canListenToEngine, let engine = a.powerplant else { return .undescribed }
        return engine.canBeWatchedInFlight ? nil : .twin
    }

    /// The notice that the pilot has neither closed nor muted.
    private var openNotice: EngineMoment.ID? { mode == .notices && !isMuted && !isClosed ? noticed?.id : nil }

    /// After OK or Mute it does not come back when the app is started again, and after "Warn me again" it does. The newest report tells
    /// (`recallFlight`): of this part of the flight, or of the one before as long as this one is too short to be written. But until that one was asked,
    /// only a newer notice changes it.
    private func writeNotice() {
        keep()
        guard !isFirst || noticed != nil, let r = reports.first, r.openNotice != openNotice else { return }
        reports[0].openNotice = openNotice
        store.save(reports[0])
        assert(reports[0].openNotice == openNotice)
    }

    /// The pilot has seen the list of this flight. In the air it does not show everything, and then it is not read.
    func read(_ r: EngineFlightReport) {
        guard !isUnderWay(r) else { return }
        if let noticed, report(with: noticed)?.id == r.id { self.noticed = nil; writeNotice() }
        for i in reports.indices {
            // A later part of the flight can say that a notice of this one is still open.
            let other = reports[i], isUnread = other.id == r.id && other.isUnread
            let isOpen = other.openNotice != nil && r.moments.contains { $0.id == other.openNotice }
            guard isUnread || isOpen else { continue }
            if isUnread { reports[i].isUnread = false }
            if isOpen { reports[i].openNotice = nil }
            store.save(reports[i])
        }
        landed = unread()
        showBanner()
        assert(landed?.id != r.id)
    }

    func muteThisFlight(_ on: Bool = true) {
        isMuted = on
        mutedAt = clock
        unsaid = nil
        writeNotice()
        showBanner()            // what came meanwhile is in the list (`take`), and what was there before is back
        assert(isWatching || current == nil)
    }

    // MARK: the flight

    /// Every few seconds while the app runs, with the microphone on or off. `now`: seconds on a clock that never jumps. `date`: the time of day.
    ///
    /// `filed`: the airplane of the flight plan, whether it can be listened to or not. `only`: with none filed, the only one in the hangar that can.
    func follow(_ filed: AircraftProfile?, only: AircraftProfile? = nil, _ air: FlightConditions, gravity: SIMD3<Double>?, now: Double, date: Date) {
        let begins = gate.follow(air, now: now)
        clock = now
        self.air = air
        if air.groundKt == nil && !gate.isSlow { heardBlindAt = heardAt }
        if isLost(now) { gate.stop() }
        if begins || !gate.isFlying {
            // Slow, lost, or back after the app was asleep for long: it was over when it was last seen to fly, or last heard.
            end(at: max(startedAt, fastAt, begins || air.groundKt == nil ? heardAt : heardBlindAt), isLanded: gate.isParked)
        } else if let a = airplane(filed, only), isAnother(a) {
            end(at: now, isLanded: false)
        }
        if begins {
            begunAt = now
            isDecided = false
        }
        if gate.isFlying { decide(filed, only, date) } else { waitForFlight() }
        if watch == nil, gate.isFlying, let a = airplane(filed, only) { begin(a, now: now, date: date) }
        if gate.isFlying { followHeight(now) }
        guard let watch else {
            if gate.isFlying {
                endedAt = gate.lastFast
                if filed == nil && wasFiled { rememberUnwatched(date) }
            }
            showBanner()
            return
        }
        if gate.lastFast == now { fastAt = now }
        if watch.follow(air, gravity: gravity, now: now) { log?.climbed(air, at: now) }
        if now - keptAt >= EngineFlightMonitor.keepEvery { keep() }
        showBanner()
        assert(current != nil)
    }

    /// What flies, as far as is known. A pilot can clear the flight plan in the air, but not change the airplane: then it is still the one that was
    /// filed, also when nobody can listen to it, and never another one that the hangar has. nil: nobody knows yet whether this is the flight from before.
    private func airplane(_ filed: AircraftProfile?, _ only: AircraftProfile?) -> AircraftProfile? {
        assert(gate.isFlying)
        if let filed { return filed }
        if let only, !wasFiled || only.id == aircraft?.id { return only }
        return isDecided ? aircraft : nil
    }

    /// Not the airplane that is being watched, or not with these engine details.
    private func isAnother(_ a: AircraftProfile) -> Bool {
        a.id != aircraft?.id || a.powerplant != aircraft?.powerplant || EngineFlightMonitor.obstacle(to: a) != nil
    }

    /// Nobody begins a takeoff from here. Where the height stays unknown, the speed tells.
    private var isHigh: Bool {
        assert(gate.isFlying)
        guard let ft = air.heightFt else { return (air.groundKt ?? 0) >= FlightGate.fastKt }
        return ft > EngineFlightMonitor.goesOnFt
    }

    /// A flight has begun. Is it another one, or the one before that goes on? As long as nobody knows, nothing is forgotten, and nothing recalled.
    private func decide(_ filed: AircraftProfile?, _ only: AircraftProfile?, _ date: Date) {
        if let filed {
            // Another airplane is another flight. But whoever files one in the air has only corrected which one it is, as far as anybody can know. Mute
            // ends even then (`goesOnWithin` says why).
            if let aircraft, aircraft.id != filed.id, !isDecided || isMuted || gate.lastFast < clock { forgetFlight() }
            wasFiled = true
        }
        let isRecent = clock - endedAt < EngineFlightMonitor.goesOnWithin
        let isHeightKnown = air.heightFt != nil || clock - begunAt >= EngineFlightMonitor.heightAfter
        guard !isDecided, isHeightKnown || !(isRecent || isFirst) else { return }
        isDecided = true
        if !(isRecent && isHigh) {
            let isMeant = isMuted && mutedAt >= begunAt         // Mute in the first seconds means this flight, and not the one before
            forgetFlight()
            if isMeant { isMuted = true }
        }
        if !(isFirst && isHigh && filed == nil && recallUnwatched(date)) {
            forgetUnwatched()
            if isFirst && isHigh { recallFlight(filed ?? only, date) }
        }
        isFirst = false
        if noticed != nil { writeNotice() }         // the pilot can have muted it meanwhile, or wanted nothing in flight
        assert(gate.isFlying)
    }

    /// It does not fly, as far as is known.
    private func waitForFlight() {
        assert(!isWatching)
        isLow = false
        showOldNews()
        guard gate.isParked else { return }
        isFirst = false
        forgetFlight()
        forgetUnwatched()
        closeFlight()
    }

    /// It was seen on the ground: nothing of the last flight comes back after the next start of the app.
    private func closeFlight() {
        guard let r = reports.first, r.isOver != true else { return }
        reports[0].isOver = true
        reports[0].openNotice = nil
        store.save(reports[0])
        assert(reports[0].isOver == true)
    }

    /// It was seen to land, or this is another flight: what the pilot wanted in the one before, and has not read, is not for this one.
    private func forgetFlight() {
        if isMuted { isMuted = false }
        if !closed.isEmpty { closed.removeAll() }
        noticed = nil
        isClosed = false
        if !earlier.isEmpty { earlier.removeAll() }
        if watch == nil { aircraft = nil; wasFiled = false }
        endedAt = -.infinity
        assert(!isMuted && noticed == nil)
    }

    /// The first flight since the app was started, and it is high up already: iOS has ended the app in flight. A notice that nobody has closed comes
    /// back, and when no airplane is filed any more, the one that it listened to. Mute does not, because nobody knows whether this is still the
    /// same flight. `a`: what flies, if that is known.
    private func recallFlight(_ a: AircraftProfile?, _ date: Date) {
        loadReports()
        guard let i = reports.firstIndex(where: { $0.id != current?.id }), reports[i].isOver != true else { return }
        let r = reports[i], away = date.timeIntervalSince(r.through)
        guard away >= 0, away < EngineFlightMonitor.goesOnWithin, a == nil || a?.id == r.aircraftID else { return }
        earlier = parts(from: i)
        if a == nil {
            aircraft = AircraftProfile(id: r.aircraftID, callsign: r.callsign, type: r.type, powerplant: r.engine)
            wasFiled = true
        }
        guard let id = r.openNotice, let its = reports.first(where: { $0.moments.contains { $0.id == id } }), its.isUnread,
              let n = its.moments.first(where: { $0.id == id }) else { return }
        noticed = n
        noticedAt = clock
        assert(!isClosed)
    }

    /// The pilot has cleared the plan of an airplane that nobody can listen to, and no report tells what flies. Should iOS end the app now, the only
    /// airplane with engine details would be taken for it.
    private func rememberUnwatched(_ date: Date) {
        guard let aircraft, clock - rememberedAt >= EngineFlightMonitor.keepEvery else { return }
        rememberedAt = clock
        // p10: alloc-ok every ten minutes
        settings.set(try? JSONEncoder().encode(Unwatched(aircraft: aircraft, at: date)), forKey: EngineFlightMonitor.unwatchedKey)
        assert(!isWatching)
    }

    /// True when it is that flight that goes on.
    private func recallUnwatched(_ date: Date) -> Bool {
        guard let data = settings.object(forKey: EngineFlightMonitor.unwatchedKey) as? Data,
              let last = try? JSONDecoder().decode(Unwatched.self, from: data) else { return false }
        let away = date.timeIntervalSince(last.at)
        guard away >= 0, away < EngineFlightMonitor.goesOnWithin else { return false }
        aircraft = last.aircraft
        wasFiled = true
        return true
    }

    /// It has landed, or another airplane is being watched.
    private func forgetUnwatched() {
        rememberedAt = -.infinity
        if settings.object(forKey: EngineFlightMonitor.unwatchedKey) != nil { settings.set(nil, forKey: EngineFlightMonitor.unwatchedKey) }
    }

    /// The report at this place, and those before it that belong to the same flight: iOS can end the app more than once in one.
    private func parts(from i: Int) -> [EngineFlightReport.ID] {
        var all = [reports[i].id], next = reports[i]
        for r in reports.dropFirst(i + 1).prefix(EngineFlightStore.most) {
            guard r.isOver != true, r.aircraftID == next.aircraftID, next.start.timeIntervalSince(r.through) < EngineFlightMonitor.goesOnWithin else { break }
            all.append(r.id)  // p10: alloc-ok once per start of the app
            next = r
        }
        assert(all.count <= EngineFlightStore.most + 1)
        return all
    }

    /// No speed, and no engine for many looks: the device is in a building. In the air the engine is heard, also when GPS is gone. Where nothing
    /// listens, only the time tells.
    private func isLost(_ now: Double) -> Bool {
        assert(unheard >= 0)
        guard gate.isFlying, air.groundKt == nil else { return false }
        guard isWatching else { return now - gate.lastFast > EngineFlightMonitor.lostUnheard }
        if now - fastAt > EngineFlightMonitor.lostForGood { return true }
        if unheard >= EngineFlightMonitor.lostLooks { return now - fastAt > EngineFlightMonitor.lostAfter }
        return now - max(heardAt, fastAt) > EngineFlightMonitor.lostUnheard
    }

    private func followHeight(_ now: Double) {
        assert(gate.isFlying)
        let isLowNow = (air.heightFt ?? .infinity) < (isLow ? EngineFlightMonitor.quietEndsFt : EngineFlightMonitor.quietBelowFt)
        if isLowNow && !isLow { lowSince = now }
        isLow = isLowNow
        assert(!isLow || lowSince <= now)
        guard signal != nil else { return }
        // A sound that has waited needs the speaker now.
        if !roomSince.isFinite { roomSince = now }
        if now - roomSince < EngineFlightMonitor.longestRoom { makeRoom(now: now) } else { unsaid = nil }
    }

    /// What was noticed in an earlier flight and not read, also when the app was ended since then.
    private func showOldNews() {
        guard !hasLooked else { return }
        hasLooked = true
        loadReports()
        landed = landed ?? unread()
        showBanner()
        assert(landed == nil || landed?.isUnread == true)
    }

    /// Listening in flight was switched off, or this build does not have it.
    func stop() {
        end(at: max(clock, startedAt), isLanded: true)
        forgetFlight()          // a flight that ended before can have left something too
        forgetUnwatched()
        gate = FlightGate()
        // The pilot does not want to hear of it now, and the list has it.
        for r in reports.prefix(EngineFlightStore.most) where r.isUnread { read(r) }
        landed = nil
        showBanner()
        assert(!isWatching && banner == nil)
    }

    private func begin(_ a: AircraftProfile, now: Double, date: Date) {
        aircraft = a
        guard EngineFlightMonitor.obstacle(to: a) == nil, let spec = a.powerplant, let watch = EngineFlightWatch(spec: spec) else { return }
        self.watch = watch
        watch.rest(until: roomUntil)
        if isDecided { forgetUnwatched() }          // before that it can still be the flight of an airplane that nobody can listen to
        accept(a.id, false)
        startedAt = now
        fastAt = now
        lookedAt = now
        heardAt = now
        keptAt = now
        unheard = 0
        isUnheard = false
        silence = EngineSilence()
        silence.end(at: now)
        wellSince = now
        stage = watch.stage
        let report = EngineFlightReport(aircraftID: a.id, callsign: a.callsign, type: a.type, engine: spec, start: date)
        current = report
        log?.begin(report, at: now)
        assert(isWatching)
    }

    /// `isLanded`: it was seen to land. Else it can go on, and what belongs to it stays (`forgetFlight`).
    private func end(at time: Double, isLanded: Bool) {
        guard watch != nil, var report = current else { return }
        report.end = report.start.addingTimeInterval(time - startedAt)          // the time of day can be set in between
        if isLanded { noticed = nil; report.isOver = true } else { earlier.append(report.id) }  // p10: alloc-ok once per part of a flight
        if earlier.count > EngineFlightStore.most { earlier.removeFirst() }
        current = withSilence(report, until: time)
        keep()
        if isLanded { closeFlight() }           // this part can be too short to be written, and then it is the one before that is over
        log?.end("the flight is over")
        if let current, current.isUnread { landed = current }
        watch = nil
        stage = nil
        current = nil
        unsaid = nil
        endedAt = time
        if isLanded { forgetFlight() }
        showBanner()
        assert(!isWatching && stage == nil)
    }

    /// Write what there is of this flight. Also when the app goes away: nobody knows whether it comes back.
    func keep() {
        guard let watch, var report = current else { return }
        keptAt = clock
        report.looks = watch.looks
        report.heard = watch.heardLooks
        report.compared = watch.comparedLooks
        report.isUnread = !report.moments.isEmpty           // nobody knows whether the app will see the landing
        report.openNotice = openNotice
        let length = report.end?.timeIntervalSince(report.start) ?? clock - startedAt
        guard length >= EngineFlightMonitor.shortest || !report.moments.isEmpty else {
            if reports.contains(where: { $0.id == report.id }) { forget(report) }       // it looked longer when it was saved on the way
            return
        }
        report.points = points(watch.trend)
        current = report
        if report.end == nil {          // iOS can end the app from here on, and nobody would add the silence since the last look
            report.ranFor = (clock - startedAt).rounded()
            report = withSilence(report, until: clock)
        }
        loadReports()
        reports.removeAll { $0.id == report.id }
        reports.insert(report, at: 0)  // p10: alloc-ok once per notice, and every ten minutes
        isDiskFull = !store.save(report)
        for r in reports.dropFirst(EngineFlightStore.most) { store.remove(r) }
        reports = [EngineFlightReport](reports.prefix(EngineFlightStore.most))  // p10: alloc-ok as often as the line that inserts
        assert(reports.count <= EngineFlightStore.most && reports.first?.id == report.id)
    }

    // MARK: silence

    /// On each tick: why nothing can listen now. nil: it listens, or it pauses between two looks.
    func hears(_ why: EngineFlightReport.Gap.Why?, now: Double) {
        guard isWatching else { return }
        clock = now
        silence.follow(why, at: now)
        showBanner()
        assert(silence.since <= now)
    }

    /// The time since the last look goes into the report when it was long.
    private func withSilence(_ r: EngineFlightReport, until time: Double) -> EngineFlightReport {
        guard time - lookedAt > EngineFlightMonitor.gap, r.gaps.count < EngineFlightMonitor.mostGaps else { return r }
        var r = r
        // p10: alloc-ok at the end of a gap, and until then each time that a page of it is drawn
        r.gaps.append(.init(at: (lookedAt - startedAt).rounded(), seconds: (time - lookedAt).rounded(), why: silence.most))  // p10: alloc-ok see above
        assert(r.gaps.count <= EngineFlightMonitor.mostGaps)
        return r
    }

    /// Why nobody must count on it now. nil: it listens.
    private var silent: Silence? {
        guard isWatching else {
            guard let aircraft else { return .noAirplane }
            return accepted.contains(aircraft.id) ? nil : EngineFlightMonitor.obstacle(to: aircraft)
        }
        // Back from another app, the microphone gets its time to start. Anything else has stood in the way all along.
        if let why = silence.why, why != .hidden, clock - (why == .microphone ? silence.since : lookedAt) >= EngineFlightMonitor.gap { return .deaf(why) }
        return isUnheard ? .unheard : nil
    }

    /// After a look: was the engine heard, and has the last silence been over for so long that the next one is news?
    private func followHearing(_ heard: EngineFlightWatch.Heard) {
        unheard = heard.isEngine ? max(0, unheard - 1) : min(unheard + 1, 2 * EngineFlightMonitor.lostLooks)
        isUnheard = unheard >= EngineFlightMonitor.mostUnheard || (isUnheard && unheard > EngineFlightMonitor.fewUnheard)
        // In voices one look of some is taken for the engine. A flight does not last longer because of them.
        if heard.isEngine && unheard == 0 { heardAt = lookedAt }
        if isUnheard { wellSince = lookedAt }
        if !closed.isEmpty && lookedAt - wellSince >= EngineFlightMonitor.newsAgain { closed.removeAll() }
        assert(wellSince <= lookedAt)
    }

    private func points(_ trend: EngineTrend) -> [EngineFlightReport.Point] {
        var out: [EngineFlightReport.Point] = []
        out.reserveCapacity(trend.count)  // p10: alloc-ok as often as `keep`
        for i in 0..<trend.count {
            let p = trend[i], isHeard = p.rpm.isFinite
            out.append(.init(at: (p.time - startedAt).rounded(), rpm: isHeard ? p.rpm.rounded() : nil,  // p10: alloc-ok as often as `keep`
                             jumps: isHeard && p.jumps.isFinite ? (p.jumps * p.rpm / 100).rounded() / 10 : nil,
                             between: p.between.isFinite ? (p.between * 100).rounded() / 100 : nil))
        }
        assert(out.count == trend.count)
        return out
    }

    // MARK: the sound

    /// Sound was lost, or the microphone was off.
    func startLookOver() { watch?.startLookOver() }

    /// Sound from the microphone, `now` at its end.
    func hear(_ x: UnsafeBufferPointer<Float>, clipped: Bool, now: Double, date: Date) {
        guard let watch, let heard = watch.hear(x, clipped: clipped, now: now, groundKt: air.groundKt) else { return }
        clock = now
        if heard.look.time - lookedAt > EngineFlightMonitor.gap {
            if let report = current { current = withSilence(report, until: heard.look.time) }
            wellSince = heard.look.time
        }
        lookedAt = heard.look.time + EngineLook.seconds
        silence.end(at: lookedAt)
        followHearing(heard)
        log?.looked(heard, groundKt: air.groundKt)
        if let n = heard.notice {
            // Rounded like the points: the picture ends with the last of them, and the line of this notice must not lie behind it.
            take(EngineMoment(n, map: watch.map, at: (n.time - startedAt).rounded(), date: date.addingTimeInterval(n.time - now), air: air), now: now)
        }
        if stage != watch.stage { stage = watch.stage }
        showBanner()
        assert(stage != nil)
    }

    /// From the watch, or from a test.
    func take(_ moment: EngineMoment, now: Double) {
        guard var report = current else { return }
        clock = now
        if moment.isSure {
            report.moments.removeAll {
                !$0.isSure && moment.at - $0.at < ($0.kind.isLike(moment.kind) ? EngineFlightMonitor.sameHint : EngineFlightMonitor.sameThing)
            }
            // While the flight is muted it is only for the list, and what was up before stays what comes back when the pilot takes Mute back.
            if !isMuted || noticed == nil || isClosed {
                noticed = moment
                noticedAt = now
                isClosed = isMuted
            }
        } else if report.moments.contains(where: { $0.kind.isLike(moment.kind) && moment.at - $0.at < EngineFlightMonitor.sameHint }) {
            return
        }
        // In a full list the oldest hint makes room for a notice.
        if moment.isSure && report.moments.count >= EngineFlightMonitor.mostMoments { report.moments.remove(at: report.moments.firstIndex { !$0.isSure } ?? 0) }
        if report.moments.count < EngineFlightMonitor.mostMoments { report.moments.append(moment) }  // p10: alloc-ok once per notice
        current = report
        keep()
        guard moment.isSure, mode == .notices, !isMuted else { return }
        unsaid = moment
        roomSince = isHeld ? .nan : now
        if !isHeld { makeRoom(now: now) }
        assert(noticed?.id == moment.id)
    }

    /// The sound of the notice was made.
    func signaled() { unsaid = nil }

    /// A notice comes first, also while nobody knows whether the flight goes on. What an earlier flight left behind waits for the landing: in the
    /// air it reads as news about the engine that runs now, and it would stand where the pilot has to read that nothing listens. That waits only
    /// while the airplane may be on its approach.
    private func showBanner() {
        var b: Banner?
        if let noticed, mode == .notices, !isMuted, !isClosed, !isHeld, !isDown {
            b = .notice(noticed)
        } else if let landed, isDown {
            b = .landed(landed)
        } else if gate.isFlying, mode == .notices, !isMuted, clock - begunAt >= EngineFlightMonitor.gap, !(isLow && clock - lowSince < EngineFlightMonitor.longestWait),
                  let silent, !closed.contains(silent) {
            b = .silent(silent)
        }
        if banner != b { banner = b }
        assert(banner == nil || gate.isFlying || landed != nil || noticed != nil)
    }
}
