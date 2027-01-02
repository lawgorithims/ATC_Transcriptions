import Foundation

/// Which way the airplane goes, from GPS altitude: a propeller sounds different in a climb, so only looks from the same way of flying are compared.
///
/// CODING STANDARD: Power of Ten. A fixed ring of readings.
struct ClimbMeter {
    private static let capacity = 32, spacing = 3.5
    /// Seconds that are looked back, and climb or descent that counts, feet a minute.
    static let back = 32.0, longBack = 90.0
    static let limitFpm = 220.0

    private var times = SIMD32<Double>(repeating: -.infinity), altitudes = SIMD32<Double>(repeating: 0)
    private var head = 0
    private(set) var count = 0

    /// Feet, as often as it is known. Without it the readings run out and nothing is said. False when this one was not needed.
    @discardableResult
    mutating func add(_ altitudeFt: Double?, at time: Double) -> Bool {
        guard let altitudeFt, altitudeFt.isFinite else { return false }
        let last = (head + ClimbMeter.capacity - 1) % ClimbMeter.capacity
        if count > 0 && time - times[last] < ClimbMeter.spacing { return false }
        times[head] = time
        altitudes[head] = altitudeFt
        head = (head + 1) % ClimbMeter.capacity
        count = min(count + 1, ClimbMeter.capacity)
        assert(head < ClimbMeter.capacity)
        return true
    }

    /// Feet a minute from the reading nearest to `seconds` ago to the newest. nil when they are not far enough apart.
    func fpm(over seconds: Double, now: Double) -> Double? {
        assert(seconds > 0)
        var new = -1, old = -1
        for i in 0..<count {
            let age = now - times[i]
            if age <= 20 && (new < 0 || times[i] > times[new]) { new = i }
            if age <= seconds + 2 && (old < 0 || times[i] < times[old]) { old = i }
        }
        guard new >= 0, old >= 0, times[new] - times[old] >= 0.7 * seconds else { return nil }
        return (altitudes[new] - altitudes[old]) / (times[new] - times[old]) * 60
    }

    /// The height is kept, over the longer time and over the shorter one: a descent that has just begun hardly shows over the longer. False
    /// when nobody knows.
    func isLevel(within limitFpm: Double, now: Double) -> Bool {
        assert(limitFpm > 0)
        guard let long = fpm(over: ClimbMeter.longBack, now: now), let short = fpm(over: ClimbMeter.back, now: now) else { return false }
        return abs(long) < limitFpm && abs(short) < limitFpm
    }

    /// Climbing 1, level 0, descending -1.
    func way(now: Double) -> Int {
        let v = fpm(over: ClimbMeter.back, now: now) ?? 0
        assert(v.isFinite)
        return v > ClimbMeter.limitFpm ? 1 : (v < -ClimbMeter.limitFpm ? -1 : 0)
    }
}

/// What the watch has to say, with the numbers that show why.
struct EngineNotice: Equatable {
    /// The names are kept in reports and logs.
    enum Kind: String, Codable, CaseIterable {
        /// RPM jumps from one quarter second to the next: cylinders miss now and then.
        case uneven
        /// The tones between the beats changed.
        case changed
        /// The tones between the beats got louder: one cylinder does less than the others.
        case louder
        /// RPM fell, and since then the tones between the beats are louder.
        case roughSinceDrop
        /// RPM slides down in level flight.
        case rpmSlides
        /// The tones between the beats are louder than at almost any time before in this flight.
        case loudest
        /// RPM drops steeply and comes back, again and again.
        case rpmDips
        /// RPM swings, although a governor should hold it.
        case rpmSwings

        /// Nothing but RPM was compared.
        var isOfRPM: Bool { self == .rpmSlides || self == .rpmDips || self == .rpmSwings }

        /// The tones between the beats were compared.
        var isOfTones: Bool { self == .changed || self == .louder || self == .roughSinceDrop || self == .loudest }

        /// The pilot reads the same about both.
        func isLike(_ other: Kind) -> Bool { self == other || isOfTones && other.isOfTones }
    }
    var kind = Kind.uneven
    var time = 0.0
    /// Enough to interrupt the pilot. The others wait for the list after landing.
    var isSure = true
    /// The last looks, and the earlier ones that they were compared with. Empty when only RPM was compared.
    var now = LookMean()
    var before = LookMean()
    /// How big the change is, as a share of what one cylinder makes. NaN for the kinds that do not measure it.
    var cylinders = Double.nan
    /// RPM now and before.
    var rpm = Double.nan, usualRPM = Double.nan
    /// Of `rpmSwings`: how high it goes. `rpm` is how low.
    var topRPM = Double.nan
    /// Of `rpmSlides`: when RPM was last at its usual value. Of `rpmDips` and `rpmSwings`: when they began.
    var since = Double.nan
    /// Of `uneven`: how much RPM jumps from one quarter second to the next, now and usually, in thousandths of RPM.
    var jumps = Double.nan, usualJumps = Double.nan
}

/// Listening without a pause, for one reason: it ends after `longest`, and starts again after `rest`, or after one look without the reason. What is
/// to be learned and what is suspicious have one each, so it can be ten minutes in a row, and longer while a sound keeps growing (`isNews`).
struct Hurry {
    /// Seconds.
    static let longest = 300.0, rest = 600.0
    private var since = Double.nan, restUntil = -Double.infinity
    var isOn: Bool { since.isFinite }

    /// The reason is gone.
    mutating func stop() {
        since = .nan
        restUntil = -.infinity
    }

    /// Time has passed without looks.
    mutating func pass() { since = .nan }

    /// The reason is there.
    mutating func may(now: Double) -> Bool {
        if !since.isFinite {
            since = now
        } else if now - since > Hurry.longest {
            restUntil = now + Hurry.rest
        }
        guard now >= restUntil else { since = .nan; return false }
        assert(since <= now)
        return true
    }
}

/// Compares the engine with itself, in flight.
///
/// Every airplane, every seat and every place of the device sounds different, by more than a dead cylinder does. So nothing here is
/// measured against a table: the watch learns how the engine sounds in this flight, and each later look (8 seconds of sound,
/// `EngineLook`) is compared with earlier ones. Seven questions, each with its own evidence:
///  1. Does RPM jump from one quarter second to the next more than before at this power? (Misses now and then: a fouled plug, water in
///     the fuel.) Or, in level flight, three times as much as in nearly all of it? (Hard misses, which make the engine quieter and slower as well.)
///  2. At the same RPM, did the tones between the beats change, in strength and in where they peak? (One cylinder out.)
///  3. At the same RPM, did they get louder?
///  4. RPM fell and stays down: are they louder since then? (Fixed pitch.)
///  5. Are they louder than at almost any time before in this flight?
///  6. Does RPM slide down in level flight? (`SlowLoss`. Fixed pitch.)
///  7. Does RPM drop steeply and come back, again and again? Or, with a governor, does it keep swinging? (`RPMDips`.)
///
/// What questions 2, 3 and 5 have in common: a cylinder that stops takes its own part out of the beat, so the beat gets a little weaker,
/// never stronger. When it grew, the device came nearer or the throttle was opened.
///
/// One look proves nothing. A suspicion only makes the watch listen without a pause, and it speaks up when several looks agree. What is
/// likely but not sure is marked so, and nobody is interrupted for it. The watch says that the sound changed, never what is broken, and
/// its silence never means that the engine is fine. Nor does it ever say that the engine is as before again: in simulated flights that
/// was wrong more often than right, because at another RPM a dead cylinder can be hard to hear.
///
/// CODING STANDARD: Power of Ten. All storage is made in `init`; every loop is bounded by the size of a list.
final class EngineWatch {
    /// When the next look is wanted.
    enum Pace: Equatable { case now, soon, later }

    struct Answer: Equatable {
        var pace = Pace.later
        var notice: EngineNotice?
        /// There were earlier looks at this RPM to compare with.
        var isCompared = false
        /// The throttle is back: too quiet to judge, and its RPM may be wrong too. Near idle an engine turns slower than it is looked for.
        var isTooQuiet = false
        /// RPM drops from its usual value in this look.
        var isDrop = false
        /// The engine was heard, and no voice or wind: RPM is steady enough, or moves around the value that is known.
        var isEngine = false
    }

    enum State: Equatable {
        /// The first two minutes: takeoff and the first climb are not judged.
        case settling
        /// Not enough earlier looks at this RPM yet.
        case learning
        case watching
    }

    /// What differs between engines.
    struct Limits: Equatable {
        /// Questions 2 to 5 are asked.
        var usesTones = true
        /// Question 2 is asked.
        var usesPattern = true
        var unevenTimesUsual = 2.2
        var unevenAtLeast = 1.2
        /// The limit of question 1 at this power times this.
        var unevenMore = 1.1
        var louderScoreMore = 0.0
        static let single = Limits()
        /// The sound of two engines is their sum, and their props are never quite in step: the pattern in the crank's turn does not hold
        /// still, and their beat makes RPM look uneven. No twin is watched (`PowerplantSpec.canBeWatchedInFlight`): it was tried with these.
        static let twin = Limits(usesPattern: false, unevenTimesUsual: 3, unevenAtLeast: 2, louderScoreMore: 4)
        /// One cylinder of a radial is a small part of the beat: in simulated flights the tones told of almost none that stopped. And its rhythm
        /// is read from two or three tones only, so it looks uneven more easily.
        static let radial = Limits(usesTones: false, usesPattern: false, unevenMore: 1.4)

        static func of(_ engine: PowerplantSpec) -> Limits {
            assert(engine.cylinders > 0)
            if engine.cylinders % 2 == 1 { return .radial }
            return engine.engineCount > 1 ? .twin : .single
        }
    }

    private struct Doubts: OptionSet {
        let rawValue: Int
        static let uneven = Doubts(rawValue: 1), changed = Doubts(rawValue: 2), dropped = Doubts(rawValue: 4), louder = Doubts(rawValue: 8)
        static let loudest = Doubts(rawValue: 16)
        static let ofTones: Doubts = [.changed, .louder, .loudest]
    }

    /// What the last steady looks say about the tones between the beats. The questions share these numbers.
    private struct Signs {
        /// Against earlier looks at this RPM: the pattern, and the strength alone. Each with the number of last looks in it.
        var pattern = LookCompare.Change(), strength = LookCompare.Change()
        var patternLooks = 0, strengthLooks = 0
        /// Against the beat, dB: 0 is one cylinder. The middle of the last five looks.
        var between = Double.nan
        /// That much over the second loudest earlier look of this flight, dB: against the beat, and by themselves. NaN: nothing to compare with.
        var over = Double.nan, ownOver = Double.nan
        /// Both the lines at half orders and those at whole ones are louder than in half of the earlier looks of this flight.
        var isOfBothKinds = false
        /// The beat against its usual strength in this flight, dB.
        var beat = Double.nan
        /// So many looks were compared for these, and they reach over so many seconds.
        var heard = 0, span = 0.0
        /// The pattern of the beat itself is not much further from the earlier looks than those are from each other: the sound comes from
        /// the same place.
        var isSamePlace = true
        /// There are enough earlier looks at this RPM, from this place.
        var isRPMKnown = false
        /// So many of all the earlier looks are from this place.
        var heardHere = 0
        /// The pattern is the one of the sound that was told, as far as anybody can know.
        var isLikeTold = true

        /// The beat is about as strong as before, or a little weaker, as when a cylinder stops.
        var isBeatFit: Bool { strength.levelDB > Limit.beatLeast && strength.levelDB < Limit.beatMost && isSamePlace }

        /// Over the loudest earlier looks by this much, or nobody knows.
        func areOver(_ dB: Double, own ownDB: Double) -> Bool { !(over <= dB) && !(ownOver <= ownDB) }
    }

    /// The earlier looks that question 5 compares with.
    private struct Heard {
        var all = TopTwo(), own = TopTwo(), halvesRose = 0, wholesRose = 0
        var looks = 0, here = 0, fastest = 0.0, oldest = Double.infinity, newest = -Double.infinity
        var span: Double { looks > 0 ? newest - oldest : 0 }
        var isEnough: Bool { looks >= Limit.loudestLooks && here >= Limit.loudestHere && span >= Limit.loudestSpan }
    }

    /// The two highest of many numbers.
    private struct TopTwo {
        var high = -Double.infinity, second = -Double.infinity

        mutating func add(_ x: Double) {
            if x > high { second = high; high = x } else { second = max(second, x) }
        }
    }

    /// How many looks one after the other said the same.
    private struct Times { var changed = 0, loudest = 0, fallen = 0 }

    /// How much proof it takes. Scores are natural logarithms of a likelihood ratio, the others are dB over the loudest earlier looks of the
    /// flight: against the beat, and by themselves.
    private struct Proof {
        var isSure: Bool
        // 2: the pattern, with the strength as a second witness.
        var changed: Double, changedLouder: Double, changedOver: Double, changedOwn: Double
        // 4: since RPM fell. Louder than before it fell, and a little louder than nearly all of the flight. Or much louder than that, with less else.
        var fallen: Double, fallenOver: Double, fallenOwn: Double, fallenIfLoud: Double, fallenLoud: Double, fallenLoudOwn: Double
        // 5: where earlier looks at this RPM are at hand, and where the RPM is new.
        var loudest: Double, loudestOwn: Double, loudestNew: Double, loudestNewOwn: Double
        var uneven: Int                             // 1: of the last five

        /// To interrupt the pilot.
        static let notice = Proof(isSure: true, changed: 10, changedLouder: 5, changedOver: -3, changedOwn: -4.5,
                                  fallen: 6, fallenOver: 0.75, fallenOwn: -2.25, fallenIfLoud: 3, fallenLoud: 2.25, fallenLoudOwn: -0.75,
                                  loudest: 3.5, loudestOwn: 1.5, loudestNew: 6, loudestNewOwn: 3.5, uneven: 4)
        /// For the list after landing.
        static let hint = Proof(isSure: false, changed: 8, changedLouder: 4, changedOver: -4, changedOwn: -5,
                                fallen: 6, fallenOver: -1, fallenOwn: -3, fallenIfLoud: 2, fallenLoud: 1, fallenLoudOwn: -1,
                                loudest: 2, loudestOwn: 1, loudestNew: 4, loudestNewOwn: 1.5, uneven: 3)
    }

    /// A stretch at one RPM in which nothing was wrong, or nothing but what was told.
    private struct Stretch {
        var mean = LookMean()
        var rpm = 0.0
        var time = -Double.infinity
        var place = -1
        var isDone = true
        /// It is the sound that the last notice was about.
        var isTold = false
    }

    /// The limits of the questions. Set on many simulated flights together, and checked on others.
    enum Limit {
        // 1. RPM jumps from one quarter second to the next, in thousandths of RPM. Compared with looks within this share of RPM and this many dB.
        static let unevenRPM = 0.12
        static let unevenDB = 6.0
        static let unevenDBElsewhere = 10.0         // when the device lay in another place, or in bumps. With more, a glide was compared with cruise
        static let unevenBack = 5.0                 // so much quieter than usual in this place: the throttle is back
        static let unevenTimesHighest = 1.15
        static let unevenTimesNoise = 3.0
        static let unevenLooks = 6
        // 1, at any power. Against the second highest of all earlier looks, in thousandths of RPM, and level within so many feet a minute.
        static let ragged = 3.0
        static let raggedLeast = 2.0
        static let raggedLooks = 12
        static let raggedFpm = 200.0
        /// It is told again only when it got so much worse. Looks whose RPM spreads beyond `maxSpread` are never learned, so this has to remember
        /// them. Where they were learned it takes `ragged` times as much.
        static let raggedAgain = 1.5
        static let raggedSame = 0.67                // as restless as this share of it: it is still there
        /// So much quieter than usual it is an engine at idle, carried along by rising air. Misfires cost 11 dB, in one look of five more than this.
        static let raggedQuieter = 18.0
        // 2 and 3. The beat now against before, dB.
        static let beatLeast = -5.0
        static let beatMost = 1.5
        // Beyond both, the pattern of the beat itself is another one. Share of its strength, and against the usual share.
        static let samePlaceShare = 0.25
        static let samePlaceTimesUsual = 3.0
        // 2. The pattern between the beats changed.
        static let changedSize = 0.2                // cylinders
        static let changedBefore = 1.0
        static let changedLines = 3
        static let changedAgree = 0.75
        static let changedTimes = 2
        /// The earlier looks have to reach over this many seconds. One minute alone does not show how much the sound changes by itself, so
        /// then it takes so many times more proof.
        static let changedSpan = 120.0
        static let changedBrief = 1.5
        /// And so many times more at first, none after `changedFull` seconds.
        static let changedEarly = 1.5
        static let changedFull = 600.0
        static let changedDoubt = 2.0
        static let changedDoubtOne = 6.0
        // The firing lines changed as well, so the sound comes from another place.
        static let elsewhereShare = 0.42
        static let elsewhereTimesUsual = 1.7
        static let elsewhereSize = 1.4
        static let elsewhereAnswers = 3             // of the last four
        // 3. The tones between the beats got louder. Never sure: it found nothing in the simulated engines that the others did not.
        static let louderDoubt = 2.0
        static let louderScore = 5.0
        static let louderChanged = 0.0
        static let louderOver = -4.0
        static let louderOwn = -5.0
        static let louderSize = 1.3
        static let louderRose = 0.4
        static let louderLowRose = 0.3
        static let louderTimes = 3
        // 4. Louder since RPM fell. The last looks within this share of RPM and this many seconds are taken together.
        static let dropRPM = 0.035
        static let dropSeconds = 80.0
        static let dropLeast = 0.04
        /// A valve that sticks can cost a third of RPM. With the throttle so far back the tones between the beats are much weaker than before.
        static let dropMost = 0.32
        static let dropSlack = 2.5
        static let dropRose = 0.5
        static let dropSize = 0.25
        static let dropSizeMost = 1.6
        static let dropBeat = -9.0
        static let dropTimes = 2
        static let dropTries = 8
        /// Louder than ever is not much in the first minutes. This share of what question 5 asks for then (`moreAtFirst`), and half of it by themselves.
        static let dropEarly = 0.5
        /// A sound that was told can be one that is as loud with less power, and the beat is not. So it has to be louder by itself than the second
        /// loudest earlier look, by so many dB. A cylinder that stops beside it makes it louder.
        static let dropToldOwn = 0.5
        // 5. Louder than at almost any time before in this flight.
        static let loudestLeast = -10.5             // 0.3 cylinders
        static let loudestMost = 4.0                // 1.6 cylinders: more than one can make
        static let loudestBeatLeast = -9.0
        static let loudestBeatMost = -1.5
        static let loudestLooks = 12
        static let loudestHere = 5                  // of them from where the device is now: another place can be louder by itself
        static let loudestSpan = 300.0              // seconds. With less, down to this, it takes so many dB more
        static let loudestShort = 120.0
        static let loudestBrief = 5.0
        static let loudestTimes = 2
        static let loudestSame = 3.0                // dB: what waits and was as loud as this may be the beginning of it
        static let soundAgain = 3.0                 // dB: what was told is the same while it is not so much louder or weaker
        // The highest of a few minutes is soon passed, above all while the pilot still leans: so many dB more at first, none after `loudestFull`.
        static let loudestEarly = 2.5
        static let loudestFull = 600.0
        /// After takeoff RPM only comes down. Further above every earlier RPM than this, one of the two was read wrong.
        static let loudestHigher = 1.06
        // 2 to 5. A cylinder fires in every second turn, so it fills the lines at half orders and those at whole ones. A loose part that is hit
        // once a turn leaves the half orders alone, and a louder exhaust on one side the whole ones. Each kind by itself has to give this share of
        // the score, or has to be louder than usual by this many dB. After RPM fell the half orders are enough: no exhaust can do that.
        static let eachKindShare = 0.05
        static let eachKindRise = 2.0
    }

    // Seconds.
    static let settling = 120.0
    /// A look is compared only with looks at least this much older.
    static let gap = 30.0
    /// Looks further apart than this do not follow each other.
    static let together = 65.0
    /// After a notice the watch says nothing for this long: the pilot tries carburetor heat, another tank or the mixture, and all of these
    /// change the sound. After a hint for the list, there is no other hint for this long.
    static let quiet = 180.0, quietAfterHint = 600.0
    /// A look that stays doubtful for so many seconds of listening at its RPM, without a notice, is part of the usual sound.
    static let adoption = 900.0
    /// Looks kept for the whole flight; earlier looks needed at this RPM.
    static let keep = 96, needed = 5
    private static let mostDoubts = 64
    /// So much quieter than usual, dB, the throttle is back: not judged, and not learned. Where the device has not been for long, it is so much
    /// quieter than everywhere else, and no longer than `newPlace` seconds: after that it is a quieter place.
    private static let quieter = 10.0, quieterThanElsewhere = 14.0
    /// So much less is enough when the tones say that it is at idle.
    private static let lessAtIdle = 5.0
    /// Share of RPM that it may be away from the known one, and seconds that this one is known after it was last heard.
    private static let around = 0.05, known = 600.0
    private static let newPlace = 300.0
    /// A look with so much more noise between the beats than a doubtful one does not clear it.
    private static let asClear = 1.5
    private static let clearBy = 0.1
    /// After so many quiet looks in a row, and at least `newPlace` seconds, it is no descent any more, and the sound from here is learned anew.
    private static let mostQuiet = 12
    private static let sameRPM = 0.03, stretchRPM = 0.015
    /// For so many seconds a look says how evenly the engine runs.
    private static let lately = 1_200.0

    let limits: Limits
    let hasFixedProp: Bool
    let map: HalfOrderMap
    private let compare: LookCompare
    private var pool = LookList(capacity: EngineWatch.keep + 1)
    private var doubtful = LookList(capacity: EngineWatch.mostDoubts)
    private var trail = LookList(capacity: 10)
    private var fallen = LookList(capacity: 10)
    /// The last five steady looks, at any RPM, and the last five in which the engine could be followed.
    private var recent = LookList(capacity: 5), latest = LookList(capacity: 5)
    private var near = [Int](repeating: 0, count: EngineWatch.keep + 1)
    private var nearCount = 0
    /// Those earlier looks reach over so many seconds.
    private var nearSpan = 0.0
    private var reference = LookCompare.Reference()
    private var turned = [CrankTones](repeating: CrankTones(), count: 10)
    private var scratch = [Double](repeating: 0, count: EngineWatch.keep + 1 + EngineWatch.mostDoubts)
    private var stretch = Stretch()
    private var climb = ClimbMeter()
    private var slowLoss = SlowLoss(), dips: RPMDips
    /// RPM of the last look at the engine, and when RPM was last around it. And that of the last look that could be followed.
    private var knownRPM = Double.nan, knownAt = -Double.infinity, followedRPM = Double.nan
    private var isSlideNear = false

    /// Where the device lies: a number that no other place had. And the last number given.
    private var place = 0, places = 0
    /// When the first look in this place was.
    private var placeSince = Double.nan
    private var uneven = LastAnswers(5), ragged = LastAnswers(5), elsewhere = LastAnswers(4)
    /// The most restless RPM that was told (`isRaggedInLevelFlight`), and when it was last heard. Gone for so many seconds, it is told again.
    private var toldJumps = 0.0, toldAt = -Double.infinity
    /// The same of the loudest sound between the beats that was told: dB, 0 is one cylinder.
    private var toldSound = -Double.infinity, toldSoundAt = -Double.infinity
    /// The last looks when a sound was told, and from which place. And whether it was told a second time.
    private var told = LookCompare.Reference(), toldPlace = -1, isToldTwice = false
    /// How much the beat itself is another one than usual, in the last looks. Above 1 it comes from another place. One look alone can be near
    /// that limit by chance.
    private var apart = LastNumbers()
    private var sure = Times(), likely = Times(), louder = 0, fallenTries = 0
    private var firstTime = Double.nan
    private var lastTime = -Double.infinity, filedAt = -Double.infinity
    private var quietUntil = -Double.infinity, hintsQuietUntil = -Double.infinity
    private var doubting = Hurry(), learning = Hurry()
    private(set) var state = State.settling
    private var isCompared = false
    /// So many looks one after the other were too quiet. And when it was learned anew for that.
    private var quietLooks = 0, quietSince = Double.nan, anewSince = -Double.infinity
    /// The place before that, and how loud it was there. When it gets as loud again, the throttle was back (`comeBack`).
    private var louderPlace = -1, louderLevel = Double.nan
    /// The last three looks were as loud as there. One burst of power does not count.
    private var loudAgain = LastAnswers(3)
    private var pending: EngineNotice?

    init(spec: PowerplantSpec, map: HalfOrderMap) {
        self.map = map
        compare = LookCompare(map: map)
        limits = Limits.of(spec)
        hasFixedProp = spec.propeller == .fixedPitch
        dips = RPMDips(isGoverned: !hasFixedProp)
        assert(near.count == pool.capacity && turned.count == trail.capacity)
        assert(EngineWatch.needed <= LookCompare.Reference.capacity)
    }

    /// The device was moved: what was learned in the old place cannot be compared any more. RPM and its rhythm still can.
    func deviceMoved() {
        places += 1
        place = places
        placeSince = .nan
        quietLooks = 0
        loudAgain.clear()
        trail.removeAll()
        elsewhere.clear()
        apart.clear()
        startCounting()
        louderPlace = -1
        assert(place > 0 && place == places)
    }

    /// It has been so quiet for long that this is the usual sound now. Whether the throttle is back or something lies on the microphone,
    /// nobody knows, so its rhythm is not compared with the louder looks before either. Only the question about hard misses still does.
    private func learnAnew(at time: Double) {
        let before = place, level = usualLevel(onlyHere: true)
        deviceMoved()
        if level.isFinite { louderPlace = before; louderLevel = level }
        placeSince = time - EngineWatch.newPlace            // it has waited already
        doubtful.removeAll()
        uneven.clear()
        ragged.clear()
        anewSince = time
        assert(quietLooks == 0 && doubtful.count == 0)
    }

    /// It was so quiet that it was learned anew, and now it is about as loud as before that, for three looks in a row. So the throttle was back, and
    /// the device lies where it did. What was learned meanwhile is of an engine with little power: a fault that began then would be usual in it.
    private func comeBack(_ look: inout EngineLook) {
        loudAgain.add(louderPlace >= 0 && look.levelDB > louderLevel - EngineWatch.quieter / 2)
        guard loudAgain.yes == loudAgain.capacity else { return }
        let quiet = place, before = louderPlace
        deviceMoved()
        pool.keep { $0.place != quiet }
        doubtful.removeAll()
        place = before
        look.place = before
        anewSince = -Double.infinity
        assert(place < quiet && louderPlace < 0)
    }

    private func startCounting() {
        sure = Times(fallen: sure.fallen)
        likely = Times(fallen: likely.fallen)
        louder = 0
        assert(sure.changed == 0 && likely.loudest == 0)
    }

    /// Altitude in feet, as often as it is known. False when it was not needed.
    @discardableResult
    func note(altitudeFt: Double?, at time: Double) -> Bool { climb.add(altitudeFt, at: time) }

    /// One look. The speed over the ground is nil when nobody knows it.
    func take(_ look: EngineLook, groundKt: Double?) -> Answer {
        if !firstTime.isFinite { firstTime = look.time }
        if !placeSince.isFinite { placeSince = look.time }
        pending = nil
        isCompared = false
        var own = look
        own.way = climb.way(now: look.time)
        own.place = place
        let isSpeedKnown = groundKt?.isFinite ?? false
        let pace = follow(own, groundKt: isSpeedKnown ? groundKt : nil)
        if let pending, pending.isSure { learnWhatWasTold(pending, own) }
        assert(!isCompared || look.isHeard)
        return Answer(pace: pace, notice: pending, isCompared: isCompared, isTooQuiet: quietLooks > 0, isDrop: dips.isDrop, isEngine: isEngine(look))
    }

    /// RPM of a voice goes anywhere. One look at it can be followed all the same, but hardly two that have the same RPM. That of an engine whose
    /// cylinder cuts in and out swings as far, but around the value that it had before, also with a constant-speed prop.
    private func isEngine(_ look: EngineLook) -> Bool {
        let isAround = abs(look.rpm / knownRPM - 1) < EngineWatch.around && look.spread < EngineWatch.around && look.time - knownAt < EngineWatch.known
        let isSame = look.isFollowed && abs(look.rpm / followedRPM - 1) < EngineWatch.around
        if look.isFollowed { followedRPM = look.rpm }
        guard look.isHeard && look.isSteady || isSame || dips.isDrop || isAround else { return false }
        // A look can have a drop in it, but no RPM of its own.
        if look.isFollowed { knownRPM = look.rpm } else if !knownRPM.isFinite { knownRPM = dips.usualRPM }
        knownAt = look.time
        assert(knownRPM > 0)
        return true
    }

    private func follow(_ look: EngineLook, groundKt: Double?) -> Pace {
        var look = look
        let isSettled = look.time - firstTime >= EngineWatch.settling
        watchSlide(look, groundKt: groundKt, isSettled: isSettled)
        watchDips(look, isSettled: isSettled)
        guard isSettled else { return isSlideNear ? .now : .soon }
        if state == .settling { state = .learning }
        let isRagged = isRaggedInLevelFlight(look)
        guard look.isHeard, look.spread < EngineLook.maxSpread else {
            // Where the engine cannot be followed, the looks around it are not to be trusted either. Where only its RPM moves too much,
            // the look says nothing about its rhythm: a strong misfire does that as well. But it says that the engine is loud again.
            if !look.isHeard { uneven.add(false) } else if quietLooks > 0 && isLoudEnough(look) { quietLooks = 0 }
            return hurry(if: uneven.yes > 0 || ragged.yes > 0 || isSlideNear || dips.isNear || isDoubtFresh(look.time), look.time, else: .soon)
        }
        guard isLoudEnough(look) else {
            if !isRagged { quietLooks += 1 }
            if quietLooks == 1 { quietSince = look.time }
            if quietLooks >= EngineWatch.mostQuiet && look.time - quietSince >= EngineWatch.newPlace { learnAnew(at: look.time) }
            return hurry(if: isSlideNear || ragged.yes > 0, look.time, else: .later)
        }
        quietLooks = 0
        comeBack(&look)
        if look.time - lastTime > EngineWatch.together {
            uneven.clear(); startCounting()
            doubting.pass(); learning.pass()
        }
        lastTime = look.time
        var doubts = Doubts()
        if isUneven(look) || isRagged { doubts.formUnion(.uneven) }
        findNear(look)
        isCompared = hasReference
        // The rest is asked only of looks at a steady RPM. Another look says nothing about it, for or against.
        if look.isSteady && limits.usesTones {
            var signs = Signs()
            guard comparePattern(look, &signs, &doubts) else { return .now }
            compareStrength(look, &signs, &doubts)
            compareWithFlight(look, &signs, &doubts)
            judge(look, signs)
            judgeDrop(look, signs, &doubts)
        }
        keepStretch(look, doubts)
        file(look, doubts)
        assert(pool.count <= EngineWatch.keep)
        return pace(look, isToldAgain(look) ? doubts.subtracting(.ofTones) : doubts)
    }

    /// After a notice the sound that it was about is known, beside all the earlier ones, and the next notice has to be about another change.
    /// The same misses and the same sound are told again only when they get clearly worse, or come back after a long time (`lately`), and the sound once
    /// more when it begins at another RPM or in another place (`isLikeTold`). A cylinder that stops some minutes after a harmless notice is still told.
    private func learnWhatWasTold(_ notice: EngineNotice, _ look: EngineLook) {
        learnDoubtful()
        startCounting()
        uneven.clear()
        ragged.clear()
        // If RPM falls in the next minutes, the tones are compared. A notice about the rhythm says nothing about them: with those of now then, or with
        // the last good ones at this RPM. After one about the sound, with the last looks at this RPM. About half of them had that sound: compared
        // with these alone, a cylinder that stops beside it was found less often. What keeps the sound itself from being told again is `dropToldOwn`.
        if notice.kind.isOfTones && trail.count >= 5 {
            let told = LookMean(trail, last: trail.count)
            stretch = Stretch(mean: told, rpm: told.rpm, time: look.time, place: place, isDone: false, isTold: true)
        } else if notice.kind != .uneven || !hasOpenStretch || !isAtStretch(look) { stretch.isDone = true }
        forgetDrop()
        slowLoss.startOver()
        dips.startOver()
        isSlideNear = false
        if notice.kind == .uneven { keepStretch(look, []) }
        if notice.kind.isOfTones {
            isToldTwice = toldSound.isFinite
            toldSound = max(toldSound, recent.quantile(0.5, last: 5) { $0.between })
            toldSoundAt = look.time
            toldPlace = place
            told.startOver()
            for i in max(0, trail.count - 5)..<trail.count { compare.add(trail[i], to: &told) }
            compare.finish(&told)
        }
        assert(doubtful.count == 0 && (!notice.kind.isOfRPM || stretch.isDone))
    }

    // MARK: RPM

    private func watchDips(_ look: EngineLook, isSettled: Bool) {
        guard isSettled, dips.take(look, isLevel: climb.isLevel(within: RPMDips.levelFpm, now: look.time)) else { return }
        let kind = hasFixedProp ? EngineNotice.Kind.rpmDips : .rpmSwings
        tell(kind, look, .nan, Proof.notice)
        guard pending?.kind == kind else { return }
        pending?.since = dips.since
        dips.wasTold(at: look.time)
        assert(dips.since < look.time)
    }

    private func watchSlide(_ look: EngineLook, groundKt: Double?, isSettled: Bool) {
        isSlideNear = false
        guard hasFixedProp, isSettled, look.isHeard, look.spread < SlowLoss.maxSpread else { return }
        // For a moment nobody knows the speed or the height: a hole like any other. After a longer one `SlowLoss` begins anew.
        guard let groundKt, let fpm = climb.fpm(over: ClimbMeter.longBack, now: look.time) else { return }
        let isSliding = slowLoss.take(SlowLoss.Reading(time: look.time, rpm: look.rpm, groundKt: groundKt), climbFpm: fpm)
        isSlideNear = slowLoss.isNear
        if isSliding {
            tell(.rpmSlides, look, .nan, Proof.notice)
            pending?.since = slowLoss.since
        }
        assert(!isSliding || slowLoss.since < look.time)
    }

    /// Throttled back the engine makes hardly any sound between the beats, whatever is wrong with it.
    private func isLoudEnough(_ look: EngineLook) -> Bool {
        let here = usualLevel(onlyHere: true), less = map.isReadDouble(look) ? EngineWatch.lessAtIdle : 0
        if here.isFinite { return look.levelDB >= here - EngineWatch.quieter + less }
        let elsewhere = usualLevel(onlyHere: false)
        guard elsewhere.isFinite, place > 0, look.time - placeSince < EngineWatch.newPlace else { return true }
        assert(look.place == place)
        return look.levelDB >= elsewhere - EngineWatch.quieterThanElsewhere + less
    }

    /// The engine is at idle, where every engine runs unevenly, also in an airplane that rising air keeps level.
    private func isIdling(_ look: EngineLook) -> Bool {
        let here = usualLevel(onlyHere: true), usual = here.isFinite ? here : usualLevel(onlyHere: false)
        assert(look.isHeard)
        return map.isReadDouble(look) || look.levelDB < usual - Limit.raggedQuieter
    }

    /// How loud the engine was in three quarters of the last looks, in this place or in all. Not a number before there are four.
    private func usualLevel(onlyHere: Bool) -> Double {
        var recent = SIMD32<Double>(repeating: 0), n = 0, i = pool.count - 1
        while i >= 0 && n < 24 {
            if !onlyHere || pool[i].place == place {
                var at = n
                while at > 0 && recent[at - 1] > pool[i].levelDB { recent[at] = recent[at - 1]; at -= 1 }
                recent[at] = pool[i].levelDB
                n += 1
            }
            i -= 1
        }
        guard n >= 4 else { return .nan }
        let at = 0.75 * Double(n - 1), k = Int(at), next = min(k + 1, n - 1)
        assert(n <= 24 && next < n)
        return recent[k] + (at - Double(k)) * (recent[next] - recent[k])
    }

    /// 1. RPM jumps from each quarter second to the next, more than in nearly all looks of the last 20 minutes at about this power. A look that
    /// followed only one tone says nothing about it, neither now nor later.
    private func isUneven(_ look: EngineLook) -> Bool {
        guard look.unevenness.isFinite else { return false }
        // Quieter than usual from the same place, the throttle is back, and then every engine runs less evenly. How loud it was in another
        // place does not say at which power that was.
        let isBack = look.levelDB < usualLevel(onlyHere: true) - Limit.unevenBack
        var n = 0
        for i in 0..<pool.count {
            let x = pool[i]
            guard x.unevenness.isFinite, isFromHere(x) || !isBack, isAtThisPower(x, look) else { continue }
            sortIn(x.unevenness, &n)
        }
        guard n >= Limit.unevenLooks else { return false }
        let usual = (scratch[(n - 1) / 2] + scratch[n / 2]) / 2, high = max(scratch[n < 12 ? n - 1 : n - 2], toldJumps)
        let limit = limits.unevenMore * max(limits.unevenTimesUsual * usual, Limit.unevenTimesHighest * high, limits.unevenAtLeast,
                                            Limit.unevenTimesNoise * look.unevennessNoise)
        let isBad = look.unevenness > limit
        uneven.add(isBad)
        assert(limit > 0)
        if isBad && uneven.yes >= Proof.hint.uneven { tell(.uneven, look, .nan, Proof.hint) }
        if isBad && uneven.yes >= Proof.notice.uneven { tell(.uneven, look, .nan, Proof.notice) }
        pending?.jumps = look.unevenness
        pending?.usualJumps = usual
        return isBad
    }

    /// 1, at any power. When a good part of the firings is missing, the engine gets so much quieter and RPM so restless that it looks like
    /// a throttle that is back, where every engine runs less evenly. But an airplane that has stayed level for a minute and a half does not
    /// glide: its engine works, unless the air carries it (`isIdling`).
    private func isRaggedInLevelFlight(_ look: EngineLook) -> Bool {
        if !look.isHeard { ragged.add(false) }          // as for the other half of this question: see `follow`
        guard look.isFollowed, look.unevenness.isFinite else { return false }
        if let last = latest.last, look.time - last.time > EngineWatch.together {
            ragged.clear()
            latest.removeAll()
        }
        latest.add(look)
        if look.time - toldAt >= EngineWatch.lately { toldJumps = 0 } else if look.unevenness > Limit.raggedSame * toldJumps { toldAt = look.time }
        var n = 0
        for i in 0..<pool.count where pool[i].unevenness.isFinite && look.time - pool[i].time > EngineWatch.gap { sortIn(pool[i].unevenness, &n) }
        guard n >= Limit.raggedLooks else { return false }
        let usual = (scratch[(n - 1) / 2] + scratch[n / 2]) / 2
        let limit = max(Limit.ragged * scratch[n - 2], Limit.raggedLeast, Limit.unevenTimesNoise * look.unevennessNoise, Limit.raggedAgain * toldJumps)
        let isBad = look.unevenness > limit && climb.isLevel(within: Limit.raggedFpm, now: look.time) && !isIdling(look)
        ragged.add(isBad)
        assert(limit > 0 && usual <= limit)
        if isBad && ragged.yes >= Proof.notice.uneven {
            tell(.uneven, look, .nan, Proof.notice)
            pending?.jumps = look.unevenness
            pending?.usualJumps = usual
            for i in 0..<latest.count where pending?.kind == .uneven && latest[i].unevenness.isFinite {
                toldJumps = max(toldJumps, latest[i].unevenness)
                toldAt = look.time
            }
        }
        return isBad
    }

    /// Puts a number in its place among the first `n` of `scratch`.
    private func sortIn(_ x: Double, _ n: inout Int) {
        assert(n < scratch.count && !x.isNaN)
        var at = n
        while at > 0 && scratch[at - 1] > x { scratch[at] = scratch[at - 1]; at -= 1 }
        scratch[at] = x
        n += 1
    }

    /// It says how loud the engine is here. In bumps, where RPM wanders, that goes up and down with it.
    private func isFromHere(_ x: EngineLook) -> Bool { x.place == place && x.isSteady }

    private func isAtThisPower(_ x: EngineLook, _ look: EngineLook) -> Bool {
        let age = look.time - x.time
        assert(look.rpm > 0)
        return age > EngineWatch.gap && age < EngineWatch.lately && x.time >= anewSince && abs(x.rpm / look.rpm - 1) < Limit.unevenRPM
            && abs(x.levelDB - look.levelDB) < (isFromHere(x) ? Limit.unevenDB : Limit.unevenDBElsewhere)
    }

    // MARK: the tones between the beats

    /// The last looks at this RPM (`trail`), and the earlier ones that they can be compared with (`near`, numbers in the pool).
    private func findNear(_ look: EngineLook) {
        trail.keep { abs($0.rpm / look.rpm - 1) < 0.012 && $0.way == look.way && look.time - $0.time < 300 }
        if look.isSteady { trail.add(look) }
        nearCount = 0
        var oldest = Double.infinity, newest = -Double.infinity
        for i in 0..<pool.count {
            let x = pool[i]
            guard x.isSteady, x.place == place, x.way == look.way, look.time - x.time > EngineWatch.gap,
                  abs(x.rpm / look.rpm - 1) < EngineWatch.sameRPM else { continue }
            var isInTrail = false
            for k in 0..<trail.count where trail[k].time == x.time { isInTrail = true }
            if isInTrail { continue }
            near[nearCount] = i
            nearCount += 1
            oldest = min(oldest, x.time)
            newest = max(newest, x.time)
        }
        nearSpan = nearCount > 0 ? newest - oldest : 0
        assert(nearCount <= pool.count)
        assert(trail.count <= trail.capacity)
    }

    private var hasReference: Bool { nearCount >= EngineWatch.needed }

    /// The pattern against earlier looks. False when the sound comes from another place now: then everything is learned anew.
    private func comparePattern(_ look: EngineLook, _ signs: inout Signs, _ doubts: inout Doubts) -> Bool {
        guard limits.usesPattern, hasReference else { return true }
        makeReference(look)
        turned[0] = compare.aligned(look.tones, to: reference.mean)
        let one = compare.changed(turned[0], noise: look.noise, inBand: look.inBand, from: turned[0..<1], against: reference,
                                  rpm: look.rpm, time: look.time)
        guard one.count >= 2 else { return true }
        for i in 0..<trail.count { turned[i] = compare.aligned(trail[i].tones, to: reference.mean) }
        var best = LookCompare.Change(), used = 0
        if trail.count >= 2 {
            used = min(trail.count, 5)
            best = meanChange(look, last: used, against: reference)
            let long = trail.count > 5 ? meanChange(look, last: trail.count, against: reference) : best
            if long.score > best.score { best = long; used = trail.count }
        }
        // More than one cylinder can make, or a new pattern in the beat itself: the device was moved, or somebody sits in front of it.
        let isElsewhere = one.elsewhere > max(Limit.elsewhereShare, Limit.elsewhereTimesUsual * one.usually)
            || (best.size > Limit.elsewhereSize && best.score > Limit.changedDoubt)
        elsewhere.add(isElsewhere)
        assert(used <= trail.count)
        if elsewhere.yes >= Limit.elsewhereAnswers {
            deviceMoved()
            doubtful.removeAll()
            return false
        }
        guard !isElsewhere else { return true }
        if one.score > Limit.changedDoubtOne || best.score > Limit.changedDoubt { doubts.formUnion(.changed) }
        signs.pattern = best
        signs.patternLooks = used
        if toldSound.isFinite { signs.isLikeTold = isLikeTold(look, best.size) }
        apart.add(one.elsewhere / max(Limit.samePlaceShare, Limit.samePlaceTimesUsual * one.usually))
        signs.isSamePlace = apart.middle <= 1
        return true
    }

    /// It sounds as it did when a sound was told: less than half as far from that as from the usual one. At another RPM or from another place
    /// nobody knows that. There it is the same when it was there from the first look on. When it began only then, it can be a cylinder that stops, and
    /// is told once more.
    private func isLikeTold(_ look: EngineLook, _ size: Double) -> Bool {
        assert(trail.count > 0)
        guard told.count >= EngineWatch.needed, toldPlace == place, abs(look.rpm / told.rpm - 1) < EngineWatch.sameRPM else {
            return isToldTwice || !(trail[0].between < toldSound - Limit.soundAgain)
        }
        for i in 0..<trail.count { turned[i] = compare.aligned(trail[i].tones, to: told.mean) }
        return meanChange(look, last: min(trail.count, 5), against: told).size < size / 2
    }

    /// This look alone is the sound that was told, or less than half of that away from it. It waits for its verdict like any other, but it is no reason
    /// to hurry. Else the next fault would begin when the time for that is used up.
    private func isToldAgain(_ look: EngineLook) -> Bool {
        guard look.isSteady, limits.usesTones, toldSound.isFinite, told.count >= EngineWatch.needed, toldPlace == place,
              abs(look.rpm / told.rpm - 1) < EngineWatch.sameRPM else { return false }
        turned[0] = compare.aligned(look.tones, to: told.mean)
        let away = compare.changed(turned[0], noise: look.noise, inBand: look.inBand, from: turned[0..<1], against: told, rpm: look.rpm, time: look.time)
        assert(away.count <= CrankComb.slots)
        return away.count >= 2 && away.size < pow(10, toldSound / 20) / 2
    }

    /// The twelve earlier looks that are nearest in RPM and time, turned onto each other.
    private func makeReference(_ look: EngineLook) {
        var best = LookRanking()
        for k in 0..<nearCount {
            let x = pool[near[k]]
            best.offer(near[k], mark: abs(x.rpm / look.rpm - 1) * 200 + (look.time - x.time) / 600)
        }
        reference.startOver()
        for i in 0..<best.count { compare.add(pool[best[i]], to: &reference) }
        compare.finish(&reference)
        assert(reference.count == best.count && reference.count >= EngineWatch.needed)
    }

    private func meanChange(_ look: EngineLook, last n: Int, against r: LookCompare.Reference) -> LookCompare.Change {
        assert(n >= 1 && n <= trail.count)
        var tones = CrankTones(), noise = HalfOrders.zero
        let from = trail.count - n, share = 1 / Float(n)
        for i in from..<trail.count {
            tones.re += turned[i].re * share
            tones.im += turned[i].im * share
            noise += trail[i].noise * share
        }
        return compare.changed(tones, noise: noise * share, inBand: look.inBand, from: turned[from..<trail.count], against: r,
                               rpm: look.rpm, time: look.time)
    }

    /// The strength alone, against earlier looks at this RPM.
    private func compareStrength(_ look: EngineLook, _ signs: inout Signs, _ doubts: inout Doubts) {
        guard hasReference, trail.count >= 2 else { return }
        let before = usual()
        var best = compare.louder(LookMean(trail, last: 5), than: before, slack: 1), used = min(trail.count, 5)
        if trail.count > 5 {
            let long = compare.louder(LookMean(trail, last: trail.count), than: before, slack: 1)
            if long.score > best.score { best = long; used = trail.count }
        }
        if best.score > Limit.louderDoubt { doubts.formUnion(.louder) }
        signs.strength = best
        signs.strengthLooks = used
        signs.isRPMKnown = true
        assert(used <= trail.count)
    }

    /// The last 30 of the earlier looks.
    private func usual() -> LookMean {
        var mean = LookMean()
        for k in max(0, nearCount - 30)..<nearCount { mean.add(pool[near[k]]) }
        assert(mean.count <= 30)
        return mean
    }

    /// Against all of the flight, at any RPM and with the device in any place. Both against the beat and by themselves: when only the beat
    /// fades, because of the place or the RPM, everything between looks louder.
    private func compareWithFlight(_ look: EngineLook, _ signs: inout Signs, _ doubts: inout Doubts) {
        guard look.murk < EngineLook.mostMurk, look.between.isFinite else { return }
        recent.keep { look.time - $0.time < 70 }
        recent.add(look)
        let atHalves = recent.quantile(0.5, last: 5) { $0.betweenHalves }, atWholes = recent.quantile(0.5, last: 5) { $0.betweenWholes }
        let between = recent.quantile(0.5, last: 5) { $0.between }
        var h = Heard()
        for i in 0..<pool.count { hear(pool[i], atHalves, atWholes, &h) }
        // What waits for an answer was heard all the same. It counts while there is too little without it, unless it was about as loud as now:
        // then it may be the beginning of this.
        if !h.isEnough { for i in 0..<doubtful.count where doubtful[i].between < between - Limit.loudestSame { hear(doubtful[i], atHalves, atWholes, &h) } }
        let n = h.looks, all = h.all, own = h.own
        guard n >= 2, look.rpm < Limit.loudestHigher * h.fastest else { return }
        let usualBeat = (scratch[(n - 1) / 2] + scratch[n / 2]) / 2
        signs.heard = n
        signs.heardHere = h.here
        signs.span = h.span
        signs.between = between
        signs.over = signs.between - all.second
        signs.ownOver = recent.quantile(0.5, last: 5) { $0.betweenDB } - own.second
        signs.isOfBothKinds = 2 * min(h.halvesRose, h.wholesRose) >= n
        signs.beat = recent.quantile(0.5, last: 5) { $0.levelDB } - usualBeat
        assert(all.second <= all.high && own.second <= own.high)
        // Another place can be louder by itself. Were it doubtful for that, it would never be learned.
        guard n >= Limit.loudestLooks, signs.span >= Limit.loudestSpan, signs.heardHere >= Limit.loudestHere else { return }
        let isLoud = look.between > max(all.second + Proof.hint.loudest, Limit.loudestLeast)
        guard isLoud && look.betweenDB > own.second + Proof.hint.loudestOwn else { return }
        if look.levelDB < usualBeat { doubts.formUnion(.loudest) }
        if !doubts.isEmpty && isNews(look) { doubting.stop() }
    }

    /// One earlier look for `compareWithFlight`. How loud the beat was goes into `scratch`, in order.
    private func hear(_ x: EngineLook, _ atHalves: Double, _ atWholes: Double, _ h: inout Heard) {
        guard x.isSteady, x.murk < EngineLook.mostMurk, x.between.isFinite, recent[0].time - x.time > EngineWatch.gap else { return }
        if x.place == place { h.here += 1 }
        h.all.add(x.between)
        h.own.add(x.betweenDB)
        if atHalves - x.betweenHalves > Limit.eachKindRise { h.halvesRose += 1 }
        if atWholes - x.betweenWholes > Limit.eachKindRise { h.wholesRose += 1 }
        h.oldest = min(h.oldest, x.time)
        h.newest = max(h.newest, x.time)
        h.fastest = max(h.fastest, x.rpm)
        sortIn(x.levelDB, &h.looks)
        assert(h.looks <= scratch.count && h.here <= h.looks)
    }

    /// Louder than what was doubtful before as well. This is something else, so it listens without a pause again, also when it has just done so for
    /// as long as it may (`Hurry`).
    private func isNews(_ look: EngineLook) -> Bool {
        var all = TopTwo(), own = TopTwo()
        for i in 0..<doubtful.count where look.time - doubtful[i].time > EngineWatch.gap && doubtful[i].murk < EngineLook.mostMurk {
            all.add(doubtful[i].between)
            own.add(doubtful[i].betweenDB)
        }
        assert(all.second <= all.high && look.between.isFinite)
        return look.between > all.second + Proof.hint.loudest && look.betweenDB > own.second + Proof.hint.loudestOwn
    }

    /// Questions 2 and 5, each for a notice and for a hint, and question 3 for a hint only.
    private func judge(_ look: EngineLook, _ signs: Signs) {
        if look.time - toldSoundAt >= EngineWatch.lately { toldSound = -.infinity }
        if signs.between > toldSound - Limit.soundAgain { toldSoundAt = look.time }
        count(&likely, look, signs, .hint)
        countLouder(look, signs)
        count(&sure, look, signs, .notice)
        assert(likely.changed >= sure.changed || pending != nil)
    }

    private func count(_ times: inout Times, _ look: EngineLook, _ signs: Signs, _ proof: Proof) {
        let p = signs.pattern
        let isDense = signs.patternLooks >= 5 && look.time - trail[trail.count - signs.patternLooks].time <= 14 * Double(signs.patternLooks)
        let young = max(0, Limit.changedFull - nearSpan) / (Limit.changedFull - Limit.changedSpan)
        let brief = max(0, 1 - nearSpan / Limit.changedSpan), more = (1 + Limit.changedEarly * young) * (1 + Limit.changedBrief * brief)
        // The other questions ask for a sound that is louder than what was told. This one does not, and would tell of it each time it comes back.
        let isTold = proof.isSure && signs.isLikeTold && signs.between <= toldSound + Limit.soundAgain
        let isChanged = signs.isBeatFit && isDense && !isTold && p.score > proof.changed * more
            && signs.strength.score > proof.changedLouder && signs.areOver(proof.changedOver, own: proof.changedOwn)
            && p.size > Limit.changedSize && p.before < Limit.changedBefore
            && p.lines >= min(Limit.changedLines, p.count) && p.agree >= Limit.changedAgree
            && min(p.atHalves, p.atWholes) > Limit.eachKindShare * p.score
        // A new RPM can meet a resonance of the cabin, and then a tone rises by itself.
        let over = moreAtFirst(signs) + (signs.isRPMKnown ? proof.loudest : proof.loudestNew), own = signs.isRPMKnown ? proof.loudestOwn : proof.loudestNewOwn
        let isLoudest = recent.count >= 5
            && signs.heard >= Limit.loudestLooks && signs.heardHere >= Limit.loudestHere && signs.span >= Limit.loudestShort
            && signs.over > over && signs.ownOver > own && signs.between > Limit.loudestLeast && signs.between < Limit.loudestMost
            && signs.beat > Limit.loudestBeatLeast && signs.beat < Limit.loudestBeatMost && signs.isOfBothKinds
        times.changed = isChanged ? times.changed + 1 : 0
        times.loudest = isLoudest ? times.loudest + 1 : 0
        if times.changed >= Limit.changedTimes { tell(.changed, look, p.size, proof) }
        if times.loudest >= Limit.loudestTimes { tell(.loudest, look, pow(10, signs.between / 20), proof) }
        assert(!isChanged || trail.count >= 5)
        assert(!isLoudest || signs.over.isFinite)
    }

    /// What was the loudest of a few minutes is soon passed. So many dB more it has to be while the earlier looks reach over so few.
    private func moreAtFirst(_ signs: Signs) -> Double {
        assert(signs.span >= 0 && Limit.loudestShort < Limit.loudestSpan && Limit.loudestSpan < Limit.loudestFull)
        return Limit.loudestEarly * max(0, Limit.loudestFull - signs.span) / (Limit.loudestFull - Limit.loudestSpan)
            + Limit.loudestBrief * max(0, Limit.loudestSpan - signs.span) / (Limit.loudestSpan - Limit.loudestShort)
    }

    private func countLouder(_ look: EngineLook, _ signs: Signs) {
        let s = signs.strength
        let isLouder = signs.isBeatFit && signs.strengthLooks >= 5 && s.score > Limit.louderScore + limits.louderScoreMore
            && signs.areOver(Limit.louderOver, own: Limit.louderOwn) && (signs.patternLooks == 0 || signs.pattern.score > Limit.louderChanged)
            && s.size > s.before && s.size < Limit.louderSize && s.rose >= Limit.louderRose && s.lowRose >= Limit.louderLowRose && elsewhere.yes == 0
            && min(s.atHalves, s.atWholes) > Limit.eachKindShare * s.score
        louder = isLouder ? louder + 1 : 0
        if louder >= Limit.louderTimes { tell(.louder, look, s.size, Proof.hint) }
        assert(!isLouder || s.size > 0)
    }

    // MARK: RPM fell

    private var hasOpenStretch: Bool { hasFixedProp && !stretch.isDone && stretch.place == place }

    /// Share of RPM that is gone since the last good stretch, when it is as much as a cylinder makes and not long ago. The silence after a
    /// notice does not count: what happens in it is told at its end.
    private func drop(_ look: EngineLook) -> Double? {
        guard hasOpenStretch, look.time - max(stretch.time, quietUntil) < 150 else { return nil }
        let down = 1 - look.rpm / stretch.rpm
        assert(stretch.rpm > 0)
        return down > Limit.dropLeast && down < Limit.dropMost ? down : nil
    }

    /// 4. RPM fell and stayed down: are the tones between the beats louder than before? A hand on the throttle makes RPM fall too, but not this.
    /// They have to be louder than in nearly all of the flight as well. So two odd looks in the climb can hide a cylinder that stops hours later.
    private func judgeDrop(_ look: EngineLook, _ signs: Signs, _ doubts: inout Doubts) {
        guard hasFixedProp, !stretch.isDone else { return }
        guard drop(look) != nil else {
            if 1 - look.rpm / stretch.rpm < 0.6 * Limit.dropLeast { forgetDrop() }
            return
        }
        doubts.formUnion(.dropped)
        fallen.keep { abs($0.rpm / look.rpm - 1) < Limit.dropRPM && look.time - $0.time < Limit.dropSeconds }
        fallen.add(look)
        guard fallen.count >= 5 else { return }
        let c = compare.louder(LookMean(fallen, last: 5), than: stretch.mean, slack: Float(Limit.dropSlack))
        let isPossible = signs.heard >= Limit.loudestLooks && c.levelDB > Limit.dropBeat && c.size > Limit.dropSize && c.size < Limit.dropSizeMost
            && c.atHalves > Limit.eachKindShare * c.score
        let isLouder = isPossible && c.rose >= Limit.dropRose && c.lowRose >= Limit.dropRose
        likely.fallen = isFallen(c.score, isLouder, isPossible, signs, .hint) ? likely.fallen + 1 : 0
        sure.fallen = isFallen(c.score, isLouder, isPossible, signs, .notice) ? sure.fallen + 1 : 0
        if likely.fallen >= Limit.dropTimes { tell(.roughSinceDrop, look, c.size, Proof.hint) }
        if sure.fallen >= Limit.dropTimes { tell(.roughSinceDrop, look, c.size, Proof.notice) }
        guard look.time > quietUntil else { return }        // nothing could be said, so the answer is not used up
        fallenTries += 1
        if sure.fallen >= Limit.dropTimes || fallenTries >= Limit.dropTries { stretch.isDone = true }
        assert(fallenTries <= Limit.dropTries)
    }

    /// With less power everything gets quieter. So a sound between the beats that is louder than ever, at less RPM, needs less proof. Right after
    /// takeoff that is not so: with the first reduction of power the beat can fade by 6 to 9 dB, and the sound between the beats hardly at all.
    private func isFallen(_ score: Double, _ isLouder: Bool, _ isPossible: Bool, _ signs: Signs, _ proof: Proof) -> Bool {
        assert(score.isFinite || !isLouder)
        if proof.isSure && stretch.isTold && !(signs.ownOver > Limit.dropToldOwn) { return false }
        let more = Limit.dropEarly * moreAtFirst(signs)
        return (isLouder && score > proof.fallen && signs.areOver(proof.fallenOver, own: proof.fallenOwn))
            || (isPossible && score > proof.fallenIfLoud && signs.areOver(proof.fallenLoud + more, own: proof.fallenLoudOwn + more / 2))
    }

    private func forgetDrop() {
        fallen.removeAll()
        likely.fallen = 0
        sure.fallen = 0
        fallenTries = 0
        assert(fallen.count == 0)
    }

    /// Remember the stretch that a drop will be measured against: at least six good looks at this RPM within 15 minutes. What was told stays the
    /// stretch as long as nothing else is odd.
    private func keepStretch(_ look: EngineLook, _ doubts: Doubts) {
        guard look.isSteady else { return }
        var n = 0
        for i in 0..<pool.count where doubts.isEmpty && isOfStretch(pool[i], look) { n += 1 }
        guard n >= 6 else {
            if hasOpenStretch && stretch.isTold && !doubts.contains(.uneven) && isAtStretch(look) { stretch.time = look.time }
            return
        }
        var mean = LookMean(), skip = max(0, n - 30)
        for i in 0..<pool.count where isOfStretch(pool[i], look) {
            if skip > 0 { skip -= 1 } else { mean.add(pool[i]) }
        }
        stretch = Stretch(mean: mean, rpm: mean.rpm, time: look.time, place: place, isDone: false)
        forgetDrop()
        assert(mean.count >= 6 && stretch.rpm > 0)
    }

    private func isAtStretch(_ look: EngineLook) -> Bool { abs(look.rpm / stretch.rpm - 1) < EngineWatch.stretchRPM }

    private func isOfStretch(_ x: EngineLook, _ look: EngineLook) -> Bool {
        assert(look.rpm > 0)
        return x.isSteady && x.place == place && look.time - x.time < 900 && abs(x.rpm / look.rpm - 1) < EngineWatch.stretchRPM && x.way == look.way
    }

    // MARK: memory and pace

    /// A good look is learned from. A doubtful one waits, until the sound is as usual again at its RPM, or it was asked about for long.
    private func file(_ look: EngineLook, _ doubts: Doubts) {
        let passed = min(look.time - filedAt, EngineWatch.together)
        filedAt = look.time
        doubtful.update { if couldClear(look, $0) { $0.waited += passed } }
        if doubts.isEmpty {
            if uneven.yes == 0 && ragged.yes == 0 && (look.isSteady || !limits.usesTones) { settle(look) }
            learn(look)
        } else {
            var own = look
            own.doubts = doubts.rawValue
            doubtful.add(own)
        }
        adopt()
        state = hasReference ? .watching : .learning
        assert(passed >= 0)
    }

    /// What was odd in `x` would be in this look as well if it were still there. A pilot who feels something tries another RPM, or a descent, and
    /// how the engine sounds there when all is well is not known. Nor does noise that covers the tones say anything. A rhythm that is odd is heard
    /// at any RPM.
    private func couldClear(_ look: EngineLook, _ x: EngineLook) -> Bool {
        assert(look.rpm > 0)
        if !limits.usesTones || Doubts(rawValue: x.doubts).isSubset(of: .uneven) { return true }
        return x.place == look.place && x.way == look.way && abs(x.rpm / look.rpm - 1) < EngineWatch.sameRPM
            && look.murk < EngineWatch.asClear * x.murk + EngineWatch.clearBy
    }

    /// A good look: what was odd until now was chance, and is learned. But when RPM fell too long ago to ask about it, this look does not answer
    /// that question (`judgeDrop`): six good looks at the new RPM do.
    private func settle(_ look: EngineLook) {
        let isFallOpen = hasOpenStretch && !isAtStretch(look)
        func isSettled(_ x: EngineLook) -> Bool { couldClear(look, x) && !(isFallOpen && Doubts(rawValue: x.doubts).contains(.dropped)) }
        for i in 0..<doubtful.count where doubtful[i].place == place && isSettled(doubtful[i]) { learn(doubtful[i]) }
        doubtful.keep { !isSettled($0) }
        assert(doubtful.count <= doubtful.capacity)
    }

    /// What was asked about for long and was never enough for a notice is part of the usual sound. Later looks go on waiting: they can be of a
    /// fault that began only now.
    private func adopt() {
        for i in 0..<doubtful.count where doubtful[i].waited > EngineWatch.adoption && doubtful[i].place == place { learn(doubtful[i]) }
        doubtful.keep { $0.waited <= EngineWatch.adoption }
        assert(pool.count <= EngineWatch.keep)
    }

    private func learnDoubtful() {
        for i in 0..<doubtful.count where doubtful[i].place == place { learn(doubtful[i]) }
        doubtful.removeAll()
        assert(pool.count <= EngineWatch.keep)
    }

    /// When there are too many, one goes from where RPM is most crowded. The looks from before the throttle went back are a crowd of their own: they
    /// have to be there when the power comes back.
    private func learn(_ look: EngineLook) {
        assert(look.place == place)
        pool.add(look)
        guard pool.count > EngineWatch.keep else { return }
        var most = 0, gone = 0
        for i in 0..<pool.count {
            var n = 0
            for k in 0..<pool.count where abs(pool[k].rpm / pool[i].rpm - 1) < 0.015
                && (pool[k].place == louderPlace) == (pool[i].place == louderPlace) { n += 1 }
            if n > most { most = n; gone = i }
        }
        pool.remove(at: gone)
        assert(pool.count == EngineWatch.keep)
    }

    /// All the questions were asked of this look. At an RPM that is new most of them are not.
    private func isJudged(_ look: EngineLook) -> Bool { look.isSteady && hasReference || !limits.usesTones }

    private func pace(_ look: EngineLook, _ doubts: Doubts) -> Pace {
        let isLearning = look.isSteady && nearCount < EngineWatch.needed
        let isDoubtful = !doubts.isEmpty || drop(look) != nil || isSlideNear || dips.isNear || uneven.yes > 0 || ragged.yes > 0
            || (!isJudged(look) && isDoubtFresh(look.time))
        if !isLearning { learning.stop() }
        if !isDoubtful { doubting.stop() }
        assert(isDoubtful || !doubting.isOn)
        if isDoubtful && doubting.may(now: look.time) { return .now }
        return isLearning && learning.may(now: look.time) ? .now : .later
    }

    /// After a look that could not be compared. A doubt that is gone does not use up the time of the next one.
    private func hurry(if isDoubtful: Bool, _ now: Double, else pace: Pace) -> Pace {
        assert(pace != .now)
        if !isDoubtful { doubting.pass() }
        return isDoubtful && doubting.may(now: now) ? .now : pace
    }

    /// What was suspicious just now still is, until a look that could be judged shows that the sound is as before.
    private func isDoubtFresh(_ now: Double) -> Bool {
        guard let last = doubtful.last else { return false }
        assert(last.time <= now)
        return now - last.time < EngineWatch.together
    }

    private func tell(_ kind: EngineNotice.Kind, _ look: EngineLook, _ cylinders: Double, _ proof: Proof) {
        guard look.time > (proof.isSure ? quietUntil : max(quietUntil, hintsQuietUntil)) else { return }
        var notice = EngineNotice(kind: kind, time: look.time, isSure: proof.isSure, cylinders: cylinders)
        switch kind {
        case .uneven:
            notice.now = LookMean(latest, last: 5)
            notice.before = atThisPower(look)
            if notice.before.count == 0 { notice.before = LookMean(pool, last: 30) }
        case .rpmSlides, .rpmDips, .rpmSwings: break
        case .roughSinceDrop: notice.now = LookMean(fallen, last: 5); notice.before = stretch.mean
        case .loudest:
            // At an RPM that is new in this flight, the last good stretch at another one has to do.
            notice.now = LookMean(recent, last: 5)
            notice.before = nearCount > 0 ? usual() : stretch.mean
        case .changed, .louder: notice.now = LookMean(trail, last: 5); notice.before = usual()
        }
        notice.rpm = kind == .rpmSlides ? slowLoss.rpm : kind.isOfRPM ? dips.lowRPM : notice.now.rpm
        notice.usualRPM = kind == .rpmSlides ? slowLoss.usualRPM : kind.isOfRPM ? dips.usualRPM : notice.before.rpm
        if kind == .rpmSwings { notice.topRPM = dips.topRPM }
        pending = notice
        if proof.isSure {
            quietUntil = look.time + EngineWatch.quiet
        } else { hintsQuietUntil = look.time + EngineWatch.quietAfterHint }
        assert(pending != nil)
    }

    /// The last 30 of the looks that `isUneven` compares with.
    private func atThisPower(_ look: EngineLook) -> LookMean {
        var mean = LookMean(), i = pool.count - 1
        while i >= 0 && mean.count < 30 {
            if isAtThisPower(pool[i], look) { mean.add(pool[i]) }
            i -= 1
        }
        assert(mean.count <= 30)
        return mean
    }
}
