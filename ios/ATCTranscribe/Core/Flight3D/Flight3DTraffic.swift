import Foundation

// Traffic: which contacts are drawn, where, at what height and in which form.
//
// A contact drawn at a wrong height is the worst error this picture can make, so the rules here are few and
// every edit must keep them:
//
//   1. No absolute altitude. Nothing in the core can hold a contact's own altitude. A contact arrives with the
//      DIFFERENCE between its altitude and ours, both measured the same way, or with the statement that no
//      such difference exists. Its drawn height is our altitude of the same input sample plus that difference.
//   2. No height, no symbol. A contact whose height cannot be compared with ours, and every contact while our
//      own altitude is not trusted, is a ring on the ground and a dashed pole, with no number beside it.
//   3. No dead reckoning. A contact is drawn where it was last reported. It glides to a new report in
//      `trafficEaseS`, stops there and stays there; it is never moved along its track.
//   4. Nothing is hidden for being close. Only identity AND matching kinematics take a contact off the picture
//      (it is then the pilot's own transponder). Every weaker match stays on it, hollow, labelled `OWN?`.

/// There is deliberately no case and no field anywhere in the core that carries a contact's absolute altitude.
enum Flight3DTrafficVertical: Equatable, Sendable {
    case relative(differenceFt: Double)              // like-with-like difference, positive = above ownship
    case onGround
    case uncomparable                                // reports an altitude, no common reference with ours now
    case unknown                                     // reports no altitude
}

struct Flight3DContactInput: Equatable, Sendable {
    var id: String                                   // ICAO hex
    var name: String?                                // callsign or registration, as the 2D map labels it
    var callsign: String?
    var registration: String?
    var position: F3Coord
    var vertical: Flight3DTrafficVertical
    var altitudeTag: String?                         // the 2D map's own tag text, verbatim; nil unless relative
    var trackDeg: Double?
    var groundSpeedKt: Double?
    var verticalRateFpm: Double?
    var reportAtS: TimeInterval                      // when the position was reported
    var isDemo: Bool                                 // seeded contacts never age
}

enum Flight3DContactForm: Int, Sendable {
    case symbol                                      // filled dart at its height, stalk to the ground
    case hollowSymbol                                // same, outline only: older than trafficHollowAfterS
    case groundDisc                                  // on the ground
    case pole                                        // ground ring and dashed pole to the scene top; no symbol,
                                                     // no altitude number
    case ownEcho                                     // hollow, labelled OWN?
}

struct Flight3DContactState: Equatable, Sendable {
    var id: String
    var labelText: String                            // cached per contact; rebuilt on ingest and at an age step only
    var position: F3Vec3                             // drawn position (symbol centre, or ground point)
    var groundM: Double                              // drawn surface under it (lowestM when off the block)
    var form: Flight3DContactForm
    var headingDeg: Double?
    var isOld: Bool
}

struct Flight3DTrafficCounts: Equatable, Sendable {
    var inRange: Int                                 // within trafficRadiusNm, after removal of expired contacts
    var shown: Int                                   // after the maxContacts cap and identity-echo hiding
    var airborne: Int                                // shown, not on the ground
    var comparable: Int                              // shown, airborne, drawn at a height
}

/// Holds the contacts between input samples: where each is drawn now, and what it has been taken for.
///
/// State is kept per ICAO id in a fixed pool, so nothing is allocated after `init`. The pool is twice the
/// number of contacts that can be kept, and a newcomer takes the slot unseen longest: with that headroom a
/// contact kept by the previous sample always still has its slot when this sample reaches it, whatever the
/// order of the list.
///
/// ⚠️ Age is decided by comparing TIMES (`nowS >= reportAtS + k x step`), never by subtracting first. On the
/// app's clock a report time is about 8e8 s, where a difference can come out a rounding step short of 15, and
/// the tracker would then sleep until a boundary it believes it has not reached. `nextTimedChangeS` returns
/// the very expressions `states` compares against, so a wake at the returned time always finds the change.
///
/// ⚠️ A contact that was not kept by the previous sample is new to the picture, even if its id was seen before
/// that: it is placed at its report at once. Easing it from wherever it was drawn some samples ago would
/// slide a symbol through places nobody reported.
struct Flight3DTrafficTracker: Sendable {
    private static let poolSize = 2 * Flight3DLimits.maxContacts
    /// A centimetre: less than one step of a Float vertex coordinate at the edge of a scene. Two drawn heights
    /// closer than this are the same height, so a target that moved by rounding alone starts no ease.
    private static let heightSettledM = 0.01
    /// The start time of an ease that is over: every later time is past its end.
    private static let settledS = -TimeInterval.infinity
    /// Age boundaries, counted in steps of `trafficAgeTextStepS` after the report: a contact is old (hollow,
    /// with an age beside it) from `hollowStep` and gone at `removeStep`.
    private static let hollowStep = Int((Flight3DLimits.trafficHollowAfterS / Flight3DLimits.trafficAgeTextStepS).rounded(.up))
    private static let removeStep = Int((Flight3DLimits.trafficRemoveAfterS / Flight3DLimits.trafficAgeTextStepS).rounded(.up))

    /// Where a contact is drawn vertically. `at` is the only case that holds a number, and that number is never
    /// the contact's own altitude: it is our altitude of one input sample plus the like-with-like difference
    /// of the same sample. A contact with no such difference has no number at all.
    private enum Height: Equatable {
        case at(m: Double)
        case pole
        case ground
    }

    /// What a contact has been taken for, judged when its report arrived and kept until the next report.
    private enum Echo: Equatable {
        case none
        case marked                                  // may be the pilot's own transponder: drawn hollow, OWN?
        case hidden                                  // is the pilot's own transponder: not drawn
    }

    /// The ownship side of one input sample, with values that are not numbers already removed.
    private struct Own {
        var coord: F3Coord?
        var anchorM: Double?
        var trackDeg: Double?
        var speedKt: Double?
    }

    private struct Candidate {
        var index: Int                               // into the contacts of the ingest being taken
        var distanceNm: Double                       // from ownship; 0 for every contact when there is no ownship
    }

    private struct Track: Sendable {
        var input: Flight3DContactInput              // the last report; its position is where the contact rests
        var seenAt = 0                               // number of the ingest that last kept it; 0 = never
        var height = Height.pole
        var fromCoord: F3Coord
        var coordEaseStartS = Flight3DTrafficTracker.settledS
        var fromHeightM = 0.0
        var heightEaseStartS = Flight3DTrafficTracker.settledS
        var echo = Echo.none
        var tightEchoRun = 0                         // consecutive new reports that matched our kinematics closely
        var labelText = ""
        var labelForm = Flight3DContactForm.pole
        var labelStep = Track.labelStale             // the age step `labelText` was built for

        static let labelStale = -1
        static let vacant = Track(
            input: Flight3DContactInput(id: "", name: nil, callsign: nil, registration: nil,
                                        position: F3Coord(latDeg: 0, lonDeg: 0), vertical: .unknown, altitudeTag: nil,
                                        trackDeg: nil, groundSpeedKt: nil, verticalRateFpm: nil, reportAtS: 0, isDemo: false),
            fromCoord: F3Coord(latDeg: 0, lonDeg: 0))

        /// Where the contact is drawn now: on the straight line from where it was drawn when its report
        /// changed to the reported point, reached after `trafficEaseS` and never passed.
        func drawnCoord(nowS: TimeInterval) -> F3Coord {
            let to = input.position
            let s = Self.progress(from: coordEaseStartS, nowS: nowS)
            assert(s >= 0 && s <= 1, "an ease runs from its start to its end and no further")
            guard s < 1 else { return to }
            let east = Flight3DGeo.wrap180(to.lonDeg - fromCoord.lonDeg)
            let out = F3Coord(latDeg: Self.between(fromCoord.latDeg, to.latDeg, s),
                              lonDeg: Flight3DGeo.wrap180(fromCoord.lonDeg + east * s))
            assert(out.latDeg.isFinite && out.lonDeg.isFinite, "a point between two finite points is finite")
            return out
        }

        /// The height the symbol is drawn at now; nil for a contact that has none.
        func drawnHeightM(nowS: TimeInterval) -> Double? {
            guard case .at(let to) = height else { return nil }
            let s = Self.progress(from: heightEaseStartS, nowS: nowS)
            return s < 1 ? Self.between(fromHeightM, to, s) : to
        }

        func isEasing(nowS: TimeInterval) -> Bool {
            Self.progress(from: coordEaseStartS, nowS: nowS) < 1 || Self.progress(from: heightEaseStartS, nowS: nowS) < 1
        }

        /// Takes this sample's report. Returns true when it is a new report (first sight, or a changed report
        /// time or position), which is when the contact's identity is judged again.
        ///
        /// `continuing` is false for a contact the previous sample did not keep: it is placed at its report at
        /// once and carries nothing over. ⚠️ The drawn position and height are read BEFORE the report is
        /// replaced, because they are measured against the old target.
        mutating func take(_ contact: Flight3DContactInput, height newHeight: Height, continuing: Bool,
                           nowS: TimeInterval) -> Bool {
            assert(contact.id == input.id || !continuing, "a slot follows one contact")
            var snapped = !continuing
            if continuing && contact.position != input.position {
                let drawn = drawnCoord(nowS: nowS)
                snapped = Flight3DGeo.distanceNm(drawn, contact.position) > Flight3DLimits.trafficSnapNm
                fromCoord = drawn
                coordEaseStartS = drawn == contact.position ? Flight3DTrafficTracker.settledS : nowS
            }
            if snapped {
                fromCoord = contact.position
                coordEaseStartS = Flight3DTrafficTracker.settledS
            }
            retarget(newHeight, snapped: snapped, nowS: nowS)
            let isNewReport = !continuing || contact.reportAtS != input.reportAtS || contact.position != input.position
            let sameLabel = continuing && contact.name == input.name && contact.altitudeTag == input.altitudeTag
                && Self.trend(contact.verticalRateFpm) == Self.trend(input.verticalRateFpm)
            if !sameLabel { labelStep = Self.labelStale }
            if !continuing {
                echo = .none
                tightEchoRun = 0
            }
            input = contact
            assert(height == newHeight, "the height class is always this sample's")
            return isNewReport
        }

        /// Moves the height target. Between two heights the symbol glides like the position does, so that a
        /// contact's height and the ownship's own eased altitude move together. Any other change (first
        /// height, no height any more, a snap) takes effect at once: there is no meaningful path between a
        /// ground ring and a height.
        private mutating func retarget(_ newHeight: Height, snapped: Bool, nowS: TimeInterval) {
            assert(nowS.isFinite, "an ease starts at a time on the caller's clock")
            defer {
                height = newHeight
                assert(heightEaseStartS <= nowS, "an ease never starts in the future")
            }
            guard !snapped, case .at(let to) = newHeight, case .at(let old) = height,
                  let drawn = drawnHeightM(nowS: nowS) else {
                heightEaseStartS = Flight3DTrafficTracker.settledS
                return
            }
            // The same target, as for a level contact while the ownship climbs: an ease under way runs on.
            guard abs(to - old) > Flight3DTrafficTracker.heightSettledM else { return }
            fromHeightM = drawn
            heightEaseStartS = abs(to - drawn) > Flight3DTrafficTracker.heightSettledM ? nowS : Flight3DTrafficTracker.settledS
        }

        /// 0...1 along an ease begun at `startS`; 1 for one that is over.
        ///
        /// ⚠️ "Over" is decided by comparing TIMES, like the ages. `(now - start) / ease` can come out a
        /// rounding step under 1 at the very instant the ease ends, and the contact would then sit a hair off
        /// its report while claiming to be still in motion.
        private static func progress(from startS: TimeInterval, nowS: TimeInterval) -> Double {
            guard nowS < startS + Flight3DLimits.trafficEaseS else { return 1 }
            let s = (nowS - startS) / Flight3DLimits.trafficEaseS
            return s > 0 ? min(s, 1) : 0
        }

        /// `from + (to - from) x s`, kept between the two so that rounding cannot carry it past the target.
        private static func between(_ from: Double, _ to: Double, _ s: Double) -> Double {
            min(max(from + (to - from) * s, min(from, to)), max(from, to))
        }

        /// -1, 0 or 1: the arrow the label shows. The label depends on the rate through this alone.
        private static func trend(_ rateFpm: Double?) -> Int {
            guard let rateFpm, rateFpm.isFinite, abs(rateFpm) >= Flight3DLimits.trendThresholdFpm else { return 0 }
            return rateFpm > 0 ? 1 : -1
        }
    }

    private var tracks: [Track]
    private var order: [Int]                         // slots kept by the last ingest, nearest first
    private var nearest: [Candidate]                 // scratch of one ingest
    private var sequence: Int                        // number of the last ingest
    private var beyondCap: Int                       // in range at the last ingest but not among the nearest kept
    private var tailRaw: String?
    private var tailKey: String
    private(set) var counts: Flight3DTrafficCounts
    /// How many label strings have been built. Read by the tests that hold `states` to building none in a
    /// steady frame; nothing draws from it.
    private(set) var labelTextBuilds: Int

    init() {
        tracks = [Track](repeating: .vacant, count: Self.poolSize)
        order = []
        nearest = []
        // The first ingest is number 2, so that a vacant slot (0) is never "kept by the previous ingest".
        sequence = 1
        beyondCap = 0
        tailRaw = nil
        tailKey = ""
        counts = Flight3DTrafficCounts(inRange: 0, shown: 0, airborne: 0, comparable: 0)
        labelTextBuilds = 0
        order.reserveCapacity(Flight3DLimits.maxContacts)
        nearest.reserveCapacity(Flight3DLimits.maxContacts)
        assert(Self.hollowStep >= 1 && Self.hollowStep < Self.removeStep, "a contact is old before it is removed")
        assert(Double(Self.hollowStep) * Flight3DLimits.trafficAgeTextStepS == Flight3DLimits.trafficHollowAfterS,
               "the label floors an age to a whole step, so a contact must turn old on one")
    }

    /// Replaces the targets, keeping per-id easing and echo state. `ownAltitudeAnchorM` is the ownship altitude of
    /// the SAME input sample the differences were computed against; a relative contact's target height is exactly
    /// ownAltitudeAnchorM + differenceFt x 0.3048. nil anchor: every relative contact takes the pole form.
    /// A contact is HIDDEN as the pilot's own transponder only on identity AND kinematics (position, track and
    /// speed all comparable and matching); any weaker match is drawn hollow as `ownEcho`.
    ///
    /// Kept: the nearest `maxContacts` of the contacts within `trafficRadiusNm` of `ownship` (of all of them,
    /// in the order given, when there is no ownship) whose report is not older than `trafficRemoveAfterS`.
    /// The caller bounds the list; every contact in it is looked at once. A contact whose position or report
    /// time is not a number is asserted and left out, as is the second of two with one id. A time that is not
    /// a number is asserted and changes nothing.
    ///
    /// Whether a contact is the pilot's own is judged when its report is new (and again if the tail changes),
    /// against the ownship of that sample, and kept until its next report. A report is evidence about one
    /// instant: comparing the same old report with later ownship positions would only add the distance flown
    /// since, and let a transponder echo drop in and out of the picture between reports.
    mutating func ingest(_ contacts: [Flight3DContactInput], ownship: F3Coord?, ownAltitudeAnchorM: Double?,
                         ownTrackDeg: Double?, ownSpeedKt: Double?, ownTail: String?, nowS: TimeInterval) {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        assert(ownAltitudeAnchorM?.isFinite ?? true, "an altitude anchor is a number or absent")
        guard nowS.isFinite else { return }
        let tailChanged = noteTail(ownTail)
        let own = Own(coord: ownship.flatMap { $0.latDeg.isFinite && $0.lonDeg.isFinite ? $0 : nil },
                      anchorM: Self.finite(ownAltitudeAnchorM), trackDeg: Self.finite(ownTrackDeg),
                      speedKt: Self.finite(ownSpeedKt))
        sequence += 1
        let inRange = selectNearest(contacts, ownship: own.coord, nowS: nowS)
        order.removeAll(keepingCapacity: true)
        for n in 0 ..< nearest.count {
            let contact = contacts[nearest[n].index]
            guard let slot = claimSlot(for: contact.id) else { continue }
            let continuing = tracks[slot].seenAt == sequence - 1
            let isNewReport = tracks[slot].take(contact, height: Self.height(of: contact.vertical, anchorM: own.anchorM),
                                                continuing: continuing, nowS: nowS)
            if isNewReport || tailChanged {
                judgeEcho(slot: slot, distanceNm: own.coord == nil ? nil : nearest[n].distanceNm, own: own,
                          countsAsReport: isNewReport)
            }
            tracks[slot].seenAt = sequence
            order.append(slot)
        }
        beyondCap = inRange - nearest.count
        counts = tally(nowS: nowS)
        assert(order.count <= Flight3DLimits.maxContacts && beyondCap >= 0, "at most maxContacts are kept")
        assert(counts.shown <= order.count && counts.comparable <= counts.airborne, "the counts nest")
    }

    /// Writes at most maxContacts states into `out` (capacity kept), nearest first.
    ///
    /// Nearest to the ownship of the last ingest. Left out: a contact hidden as the pilot's own transponder,
    /// and one whose report has reached `trafficRemoveAfterS` since (demo contacts never age). `counts` is
    /// brought up to `nowS` as well. No string is built unless a contact's label changed: after an ingest
    /// that altered what it says, or when its age crossed a text step.
    ///
    /// A symbol is placed at its height even where that is under the drawn surface: the height is what was
    /// reported against ours, and the terrain model is coarse. A pole, a ground disc and an own echo with no
    /// comparable height sit ON the drawn surface (`lowestM` where the surface has no height).
    mutating func states(nowS: TimeInterval, frame: Flight3DLocalFrame, surface: Flight3DTerrainSurface,
                         into out: inout [Flight3DContactState]) {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        out.removeAll(keepingCapacity: true)
        guard nowS.isFinite else { return }
        for n in 0 ..< order.count {
            let slot = order[n]
            guard let step = Self.ageStep(of: tracks[slot].input, nowS: nowS), tracks[slot].echo != .hidden else { continue }
            out.append(state(slot: slot, step: step, nowS: nowS, frame: frame, surface: surface))
        }
        counts = tally(nowS: nowS)
        assert(out.count == counts.shown, "what is written is what is counted as shown")
        assert(out.count <= Flight3DLimits.maxContacts, "at most maxContacts are drawn")
    }

    /// True while a drawn contact is still gliding to its report. A contact at rest never moves again until
    /// its next report, so when this is false time alone changes traffic only at `nextTimedChangeS`.
    func isEasing(nowS: TimeInterval) -> Bool {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        assert(order.count <= Flight3DLimits.maxContacts, "at most maxContacts are kept")
        guard nowS.isFinite else { return false }
        for slot in order where tracks[slot].echo != .hidden && tracks[slot].isEasing(nowS: nowS) {
            if Self.ageStep(of: tracks[slot].input, nowS: nowS) != nil { return true }
        }
        return false
    }

    /// Earliest time at which age alone changes the picture (hollow, age text step, removal). nil when none.
    ///
    /// Always later than `nowS`, and always a time at which `states` answers differently than just before
    /// it, so a caller that sleeps until then and draws cannot loop on one instant or miss the change.
    func nextTimedChangeS(nowS: TimeInterval) -> TimeInterval? {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        guard nowS.isFinite else { return nil }
        var earliestS: TimeInterval?
        for slot in order {
            guard let atS = Self.nextAgeChangeS(of: tracks[slot].input, hidden: tracks[slot].echo == .hidden, nowS: nowS) else {
                continue
            }
            if earliestS.map({ atS < $0 }) ?? true { earliestS = atS }
        }
        assert(earliestS.map { $0 > nowS } ?? true, "a timed change is always ahead")
        return earliestS
    }

    // MARK: Ingest

    /// Fills `nearest` with the contacts to keep, nearest first, and returns how many are in range at all.
    private mutating func selectNearest(_ contacts: [Flight3DContactInput], ownship: F3Coord?, nowS: TimeInterval) -> Int {
        nearest.removeAll(keepingCapacity: true)
        var inRange = 0
        for (index, contact) in contacts.enumerated() {
            let usable = contact.position.latDeg.isFinite && contact.position.lonDeg.isFinite && contact.reportAtS.isFinite
            assert(usable, "a contact has a finite position and report time")
            guard usable, Self.ageStep(of: contact, nowS: nowS) != nil else { continue }
            let distanceNm = ownship.map { Flight3DGeo.distanceNm($0, contact.position) } ?? 0
            guard distanceNm <= Flight3DLimits.trafficRadiusNm else { continue }
            inRange += 1
            offer(Candidate(index: index, distanceNm: distanceNm))
        }
        assert(nearest.count <= Flight3DLimits.maxContacts && nearest.count <= inRange, "the kept are some of those in range")
        return inRange
    }

    /// Puts a candidate in its place in `nearest`, behind those at the same distance, dropping the farthest
    /// when the list is full.
    private mutating func offer(_ candidate: Candidate) {
        assert(candidate.distanceNm >= 0 && candidate.index >= 0, "a candidate is one of the contacts, at a distance")
        var at = 0
        for k in stride(from: nearest.count, to: 0, by: -1) where nearest[k - 1].distanceNm <= candidate.distanceNm {
            at = k
            break
        }
        guard at < Flight3DLimits.maxContacts else { return }
        if nearest.count == Flight3DLimits.maxContacts { nearest.removeLast() }
        nearest.insert(candidate, at: at)
        assert(nearest.count <= Flight3DLimits.maxContacts, "the list never outgrows what it reserved")
    }

    /// The slot that follows `id`; failing that the slot unseen longest, emptied for it. nil for an id already
    /// taken in this ingest (the feed sent it twice).
    private mutating func claimSlot(for id: String) -> Int? {
        assert(tracks.count == Self.poolSize && sequence > 1, "slots are claimed from the whole pool, during an ingest")
        var oldest = 0
        for index in 0 ..< tracks.count {
            if tracks[index].seenAt > 0 && tracks[index].input.id == id {
                return tracks[index].seenAt == sequence ? nil : index
            }
            if tracks[index].seenAt < tracks[oldest].seenAt { oldest = index }
        }
        let free = tracks[oldest].seenAt < sequence - 1
        assert(free, "the pool is twice what one ingest keeps, so a slot unseen for two ingests always exists")
        guard free else { return nil }
        tracks[oldest] = .vacant
        return oldest
    }

    /// Decides what the contact in `slot` is taken for. `distanceNm` is nil when there is no ownship to be
    /// near; `countsAsReport` is false when only the tail changed.
    ///
    /// ⚠️ `hidden` is the one outcome that removes traffic from the picture. It needs the pilot's own tail on
    /// the contact AND a position, track and speed that all match ours. Nothing else may ever produce it.
    private mutating func judgeEcho(slot: Int, distanceNm: Double?, own: Own, countsAsReport: Bool) {
        let contact = tracks[slot].input
        var identity = Echo.none
        var tight = false
        if let distanceNm {
            let kinematics = Self.kinematicsMatch(contact, own: own)
            tight = kinematics && Self.positionMatches(contact, distanceNm: distanceNm,
                                                       radiusNm: Flight3DLimits.echoKinematicRadiusNm,
                                                       verticalFt: Flight3DLimits.echoKinematicVerticalFt)
            let near = Self.positionMatches(contact, distanceNm: distanceNm, radiusNm: Flight3DLimits.echoIdentityRadiusNm,
                                            verticalFt: Flight3DLimits.echoIdentityVerticalFt)
            if near && hasOwnTail(contact) { identity = kinematics ? .hidden : .marked }
        }
        if countsAsReport {
            tracks[slot].tightEchoRun = tight ? min(tracks[slot].tightEchoRun + 1, Flight3DLimits.echoKinematicSnapshots) : 0
        }
        let repeated = tracks[slot].tightEchoRun >= Flight3DLimits.echoKinematicSnapshots
        tracks[slot].echo = identity != .none ? identity : (repeated ? .marked : .none)
        assert(tracks[slot].echo != .hidden || hasOwnTail(contact), "only the pilot's own tail hides a contact")
        assert(tracks[slot].tightEchoRun >= 0, "a run of reports is counted up from none")
    }

    /// Remembers the pilot's tail in the form it is compared in. True when that form changed.
    private mutating func noteTail(_ ownTail: String?) -> Bool {
        guard ownTail != tailRaw else { return false }
        tailRaw = ownTail
        let key = Self.tailKey(ownTail)
        defer { tailKey = key }
        return key != tailKey
    }

    private func hasOwnTail(_ contact: Flight3DContactInput) -> Bool {
        guard !tailKey.isEmpty else { return false }
        return Self.tailKey(contact.callsign) == tailKey || Self.tailKey(contact.registration) == tailKey
    }

    /// A callsign or registration as it is compared: upper case, letters and digits only, so that "N123AB",
    /// "n123ab " and "N-123AB" are one aircraft.
    private static func tailKey(_ text: String?) -> String {
        guard let text else { return "" }
        return String(text.uppercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Within the radius, and within the vertical limit when the heights can be compared. A contact on the
    /// ground or without a comparable height matches on distance alone, which is why a position match never
    /// hides anything by itself.
    private static func positionMatches(_ contact: Flight3DContactInput, distanceNm: Double, radiusNm: Double,
                                        verticalFt: Double) -> Bool {
        assert(distanceNm >= 0 && radiusNm > 0 && verticalFt > 0, "a match is a distance inside positive limits")
        guard distanceNm <= radiusNm else { return false }
        if case .relative(let differenceFt) = contact.vertical { return abs(differenceFt) <= verticalFt }
        return true
    }

    /// Track and speed of both are known and agree. Anything missing is "cannot be compared", never a match.
    private static func kinematicsMatch(_ contact: Flight3DContactInput, own: Own) -> Bool {
        guard let trackDeg = finite(contact.trackDeg), let speedKt = finite(contact.groundSpeedKt),
              let ownTrackDeg = own.trackDeg, let ownSpeedKt = own.speedKt else { return false }
        return abs(Flight3DGeo.wrap180(trackDeg - ownTrackDeg)) <= Flight3DLimits.echoKinematicTrackDeg
            && abs(speedKt - ownSpeedKt) <= Flight3DLimits.echoKinematicSpeedKt
    }

    /// The height class of one sample. ⚠️ The only arithmetic on a contact's height in the whole feature:
    /// our altitude of this sample plus the like-with-like difference of this sample. No anchor, no height.
    private static func height(of vertical: Flight3DTrafficVertical, anchorM: Double?) -> Height {
        switch vertical {
        case .onGround: return .ground
        case .uncomparable, .unknown: return .pole
        case .relative(let differenceFt):
            assert(differenceFt.isFinite, "a difference is a number; a contact without one is uncomparable")
            guard let anchorM, differenceFt.isFinite else { return .pole }
            assert(anchorM.isFinite, "an anchor that is not a number was taken as no anchor before this")
            return .at(m: anchorM + differenceFt * Flight3DGeo.metersPerFoot)
        }
    }

    private static func finite(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite ? $0 : nil }
    }

    // MARK: Age

    /// How many whole age-text steps the report is old, 0 while it is younger than `trafficHollowAfterS`;
    /// nil once it has reached `trafficRemoveAfterS`. A demo contact is always 0.
    private static func ageStep(of contact: Flight3DContactInput, nowS: TimeInterval) -> Int? {
        assert(contact.reportAtS.isFinite && nowS.isFinite, "a report without a time is left out before it is aged")
        guard !contact.isDemo else { return 0 }
        guard nowS < contact.reportAtS + Flight3DLimits.trafficRemoveAfterS else { return nil }
        var step = 0
        for k in hollowStep ..< removeStep {
            guard nowS >= contact.reportAtS + Double(k) * Flight3DLimits.trafficAgeTextStepS else { break }
            step = k
        }
        assert(step == 0 || (step >= hollowStep && step < removeStep), "a step is none, or one of the old ones")
        return step
    }

    /// The next time `ageStep` answers differently: the next step boundary, or the removal. A hidden contact
    /// changes nothing on screen until it is removed and leaves the count.
    private static func nextAgeChangeS(of contact: Flight3DContactInput, hidden: Bool, nowS: TimeInterval) -> TimeInterval? {
        assert(contact.reportAtS.isFinite && nowS.isFinite, "a report without a time is left out before it is aged")
        guard !contact.isDemo else { return nil }
        let removeAtS = contact.reportAtS + Flight3DLimits.trafficRemoveAfterS
        guard nowS < removeAtS else { return nil }
        assert(Flight3DLimits.trafficAgeTextStepS > 0, "the age text has a positive step")
        guard !hidden else { return removeAtS }
        for k in hollowStep ..< removeStep {
            let atS = contact.reportAtS + Double(k) * Flight3DLimits.trafficAgeTextStepS
            if atS > nowS { return min(atS, removeAtS) }
        }
        return removeAtS
    }

    // MARK: States

    private mutating func state(slot: Int, step: Int, nowS: TimeInterval, frame: Flight3DLocalFrame,
                                surface: Flight3DTerrainSurface) -> Flight3DContactState {
        let isOld = step >= Self.hollowStep
        var position = frame.world(tracks[slot].drawnCoord(nowS: nowS), altitudeM: 0)
        let groundM = surface.heightM(x: position.x, y: position.y) ?? surface.lowestM
        position.z = tracks[slot].drawnHeightM(nowS: nowS) ?? groundM
        var form: Flight3DContactForm
        switch tracks[slot].height {
        case .at: form = isOld ? .hollowSymbol : .symbol
        case .pole: form = .pole
        case .ground: form = .groundDisc
        }
        if tracks[slot].echo == .marked { form = .ownEcho }
        if tracks[slot].labelStep != step || tracks[slot].labelForm != form {
            let input = tracks[slot].input
            tracks[slot].labelText = Flight3DWording.trafficLabel(
                name: input.name, id: input.id, form: form, altitudeTag: input.altitudeTag,
                verticalRateFpm: input.verticalRateFpm, ageS: Double(step) * Flight3DLimits.trafficAgeTextStepS)
            tracks[slot].labelStep = step
            tracks[slot].labelForm = form
            labelTextBuilds += 1
        }
        assert(position.z.isFinite && groundM.isFinite, "a contact is drawn at a finite place")
        assert(form == .symbol || form == .hollowSymbol || form == .ownEcho || position.z == groundM,
               "a contact without a symbol sits on the drawn surface")
        return Flight3DContactState(id: tracks[slot].input.id, labelText: tracks[slot].labelText, position: position,
                                    groundM: groundM, form: form, headingDeg: Self.finite(tracks[slot].input.trackDeg),
                                    isOld: isOld)
    }

    private func tally(nowS: TimeInterval) -> Flight3DTrafficCounts {
        assert(beyondCap >= 0 && order.count <= Flight3DLimits.maxContacts, "the kept and the not kept are counted apart")
        var tally = Flight3DTrafficCounts(inRange: beyondCap, shown: 0, airborne: 0, comparable: 0)
        for slot in order where Self.ageStep(of: tracks[slot].input, nowS: nowS) != nil {
            tally.inRange += 1
            guard tracks[slot].echo != .hidden else { continue }
            tally.shown += 1
            guard tracks[slot].height != .ground else { continue }
            tally.airborne += 1
            if case .at = tracks[slot].height { tally.comparable += 1 }
        }
        assert(tally.shown <= tally.inRange && tally.comparable <= tally.airborne && tally.airborne <= tally.shown,
               "the counts nest")
        return tally
    }
}
