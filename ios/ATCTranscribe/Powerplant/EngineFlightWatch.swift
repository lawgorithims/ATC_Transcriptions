import Foundation

/// What the app knows about the flight when the engine listener asks. nil: not known at the moment.
struct FlightConditions: Equatable {
    /// Over the ground, knots.
    var groundKt: Double?
    /// From GPS, feet: above the sea, and above the ground.
    var altitudeFt: Double?
    var heightFt: Double?
}

/// Is this a flight? It begins when the airplane is faster than anything on wheels at an airport and, where the height is known, has left the
/// ground: an iPad in a car must not start it. It ends after a minute below 30 knots and 500 feet. A speed that is not known changes nothing.
///
/// CODING STANDARD: Power of Ten. A few numbers and no storage.
struct FlightGate {
    /// Knots over the ground, feet above it, and seconds.
    static let beginsKt = 45.0, beginsFt = 200.0
    /// In a narrow valley the height reads far too low, because it is taken over the highest ground nearby. So fast for so long is no car either.
    static let fastKt = 80.0, fastAfter = 60.0
    static let endsKt = 30.0, endsFt = 500.0, endsAfter = 60.0
    /// After so long without a word the app was asleep, and what comes next is another flight.
    static let longestHole = 1_800.0

    private(set) var isFlying = false
    /// When it was last known to be too fast, or too high, for an airplane on the ground.
    private(set) var lastFast = -Double.infinity
    /// The last known speed and height were those of an airplane on the ground. After a minute without a word nobody knows.
    private(set) var isSlow = false
    /// That has been so for a minute. A single slow speed can be the first one of a receiver that has just started.
    var isParked: Bool { isSlow && last - slowSince >= FlightGate.endsAfter }
    /// There has been no speed for a minute, as in a hangar.
    private(set) var isBlind = false
    private var slowSince = Double.nan, fastSince = Double.nan, blindSince = Double.nan, last = -Double.infinity

    /// Every few seconds. True when a flight begins with this.
    mutating func follow(_ flight: FlightConditions, now: Double) -> Bool {
        if now - last > FlightGate.longestHole { isFlying = false; fastSince = .nan }
        if now - last > FlightGate.endsAfter { isSlow = false; blindSince = .nan }
        last = now
        guard let kt = flight.groundKt, kt.isFinite else {
            slowSince = .nan
            fastSince = .nan
            if !blindSince.isFinite { blindSince = now }
            isBlind = now - blindSince >= FlightGate.endsAfter
            return false
        }
        blindSince = .nan
        isBlind = false
        isSlow = kt < FlightGate.endsKt && (flight.heightFt ?? 0) < FlightGate.endsFt
        if !isSlow { slowSince = .nan; lastFast = now } else if !slowSince.isFinite { slowSince = now }
        if kt < FlightGate.fastKt { fastSince = .nan } else if !fastSince.isFinite { fastSince = now }
        assert(!isSlow || slowSince <= now)
        guard isFlying else {
            let isHigh = (flight.heightFt ?? .infinity) >= FlightGate.beginsFt
            isFlying = kt >= FlightGate.beginsKt && (isHigh || now - fastSince >= FlightGate.fastAfter)
            return isFlying
        }
        if isSlow && now - slowSince >= FlightGate.endsAfter { isFlying = false }
        return false
    }

    /// The flight is over, for a reason that is not in its speed.
    mutating func stop() {
        isFlying = false
        slowSince = .nan
        fastSince = .nan
        assert(!isFlying)
    }
}

/// Has the device been moved? Asked of gravity: its direction in the device, averaged over a look so that vibration does not count. In a
/// coordinated turn it stays the same, and between climb and descent it changes by less than the limit.
///
/// CODING STANDARD: Power of Ten. Three sums and no storage.
struct DeviceTilt {
    static let limitDegrees = 12.0
    /// Readings in a look that make a direction.
    static let needed = 4

    private var sum = SIMD3<Double>.zero, count = 0
    /// The direction in this place, as a sum over its looks.
    private var place = SIMD3<Double>.zero

    /// Acceleration in the device's own axes, in g.
    mutating func add(_ g: SIMD3<Double>?) {
        guard let g, g.x.isFinite, g.y.isFinite, g.z.isFinite else { return }
        sum += g
        count += 1
        assert(count > 0)
    }

    /// At the end of a look: true when the device lies in another way than in the looks before.
    mutating func isMoved() -> Bool {
        defer { startLook() }
        guard count >= DeviceTilt.needed else { return false }
        let now = sum / Double(count), long = (now * now).sum().squareRoot()
        guard long > 0.3 else { return false }          // falling: no direction
        let before = (place * place).sum().squareRoot()
        guard before > 0 else { place = now / long; return false }
        let along = (now * place).sum() / long / before
        assert(along.isFinite && abs(along) < 1.001)
        let isMoved = along < cos(DeviceTilt.limitDegrees * .pi / 180)
        place = isMoved ? now / long : place + now / long
        return isMoved
    }

    mutating func startLook() {
        sum = .zero
        count = 0
    }
}

/// RPM, its evenness and the sound between the beats over the whole flight, for the pictures beside a notice. When it is full, each two points
/// become one, and from then on each new one is made of so many looks. What was noticed stays in it: of several looks the lowest RPM counts,
/// and the highest of the other two. The newest look is always in the last point.
///
/// CODING STANDARD: Power of Ten. Fixed storage.
struct EngineTrend {
    struct Point: Equatable {
        /// Seconds on the listener's clock. Of several looks the last one's.
        var time = 0.0
        /// The lowest when RPM swung far within the look. NaN: the engine was not heard, or too quiet to be sure.
        var rpm = Double.nan
        /// How much RPM jumps from one quarter second to the next, in thousandths of RPM.
        var jumps = Double.nan
        /// How loud it is between the beats: 1 = as when one cylinder has stopped. NaN: the noise hides it.
        var between = Double.nan

        /// `fmin` and `fmax` take the other number when one is none.
        func with(_ next: Point) -> Point {
            assert(next.time >= time)
            return Point(time: next.time, rpm: fmin(rpm, next.rpm), jumps: fmax(jumps, next.jumps), between: fmax(between, next.between))
        }
    }

    static let capacity = 256
    private var points = [Point](repeating: Point(), count: EngineTrend.capacity)
    private(set) var count = 0
    /// So many looks make a point, and so many are in the last one.
    private var every = 1, inLast = 0

    /// What is no engine, or too quiet to be sure, leaves a hole.
    mutating func add(_ look: EngineLook, isSure: Bool = true) {
        let new = !isSure ? Point(time: look.time)
            : Point(time: look.time, rpm: look.swing > RPMDips.governedSwing ? look.low : look.rpm, jumps: look.isHeard ? look.unevenness : .nan,
                    between: look.isHeard && look.murk < EngineLook.mostMurk ? pow(10, look.between / 20) : .nan)
        if count > 0 && inLast < every {
            points[count - 1] = points[count - 1].with(new)
            inLast += 1
            return
        }
        if count == EngineTrend.capacity {
            count /= 2
            every *= 2
            for i in 0..<count { points[i] = points[2 * i].with(points[2 * i + 1]) }
        }
        points[count] = new
        count += 1
        inLast = 1
        assert(count <= EngineTrend.capacity)
    }

    /// The i-th point, oldest first.
    subscript(i: Int) -> Point {
        precondition(i >= 0 && i < count, "no point there")
        return points[i]
    }
}

/// Listening in flight, for one engine in one flight. It puts 8 seconds of sound together, makes a look of them (`EngineLookMaker`), asks
/// the watch (`EngineWatch`), and says when the microphone is wanted again: at once while something is learned or suspicious, for five minutes
/// at most for each of the two unless the sound keeps growing (`Hurry`), in the first two minutes and while the engine cannot be followed one
/// look every 16 seconds, and else one every 32.
///
/// CODING STANDARD: Power of Ten. The sound buffer is allocated once. A look takes about 10 ms of an M1's time, at most every 8 seconds.
final class EngineFlightWatch {
    /// What it is doing, for the screens.
    enum Stage: Equatable {
        /// Takeoff and the first climb are not judged.
        case settling
        /// There are not enough earlier looks at this RPM yet.
        case learning
        case comparing
        /// Something may be different. It listens without a pause, for a while (`Hurry`).
        case suspicious
        /// RPM moves so much that the sound of one look cannot be compared with another.
        case restless
        /// Much quieter than before, as with the throttle back. That is not compared.
        case quiet
        /// The engine cannot be followed: too much noise, or it is too quiet.
        case unheard
    }

    struct Heard {
        let look: EngineLook
        /// Something for the pilot, now or after landing.
        let notice: EngineNotice?
        /// The device was moved before this look, or while it was made.
        let isMoved: Bool
        /// It was the engine, and no voice or wind.
        let isEngine: Bool
    }

    /// Seconds without the microphone after a look.
    static let shortRest = 8.0, longRest = 24.0
    /// So many looks in a row without the engine, or with RPM that moves too much, and the screens say so.
    static let unheardLooks = 4, restlessLooks = 3
    /// So many pieces of sound in a look may be overdriven. More, and it does not count.
    static let loudPieces = 2

    let map: HalfOrderMap
    private let maker: EngineLookMaker
    private let watch: EngineWatch
    private var sound = [Float](repeating: 0, count: CrankComb.length)
    private var filled = 0, loud = 0
    private var tilt = DeviceTilt()
    private var unheard = 0, restless = 0
    /// Seconds on the listener's clock from which on the next look is wanted.
    private(set) var nextLook = -Double.infinity
    private(set) var stage = Stage.settling
    private(set) var trend = EngineTrend()
    /// Looks so far, those in which the engine was heard, and those that were compared with earlier ones.
    private(set) var looks = 0, heardLooks = 0, comparedLooks = 0
    /// In how many of the looks the microphone was overdriven.
    private(set) var loudLooks = 0

    /// nil when there is no listening to this engine in flight.
    init?(spec: PowerplantSpec) {
        guard spec.canBeWatchedInFlight, let maker = EngineLookMaker(spec: spec) else { return nil }
        self.maker = maker
        map = maker.map
        watch = EngineWatch(spec: spec, map: maker.map)
        assert(sound.count == CrankComb.length)
    }

    /// The microphone is wanted now.
    func isDue(_ now: Double) -> Bool { filled > 0 || now >= nextLook }

    /// Every few seconds, with the microphone on or off. False when the altitude was not needed.
    @discardableResult
    func follow(_ flight: FlightConditions, gravity: SIMD3<Double>?, now: Double) -> Bool {
        tilt.add(gravity)
        assert(now.isFinite)
        return watch.note(altitudeFt: flight.altitudeFt, at: now)
    }

    /// No sound is wanted before this time. For the sound of a notice: iOS plays none while the microphone is open.
    func rest(until time: Double) {
        startLookOver()
        nextLook = max(nextLook, time)
        assert(filled == 0)
    }

    /// Sound was lost, or the microphone was off: what comes next does not go on from what there is.
    func startLookOver() {
        filled = 0
        loud = 0
        tilt.startLook()
        assert(filled == 0)
    }

    /// Takes the newest sound, `now` at its end. Once 8 seconds are together it says what they told.
    func hear(_ x: UnsafeBufferPointer<Float>, clipped: Bool, now: Double, groundKt: Double?) -> Heard? {
        guard isDue(now), x.count > 0 else { return nil }
        let taken = min(x.count, sound.count - filled)
        for i in 0..<taken { sound[filled + i] = x[i] }
        filled += taken
        if clipped { loud += 1 }
        assert(filled <= sound.count)
        guard filled == sound.count else { return nil }
        let end = now - Double(x.count - taken) / PowerplantDSP.sampleRate
        let heard = judge(start: end - EngineLook.seconds, groundKt: groundKt)
        startLookOver()
        // Without a pause the rest of this sound belongs to the next look. It is less than one.
        if nextLook < end + 0.01 {
            for i in taken..<x.count { sound[i - taken] = x[i] }
            filled = x.count - taken
        }
        return heard
    }

    private func judge(start: Double, groundKt: Double?) -> Heard {
        var look = EngineLook()
        look.time = start
        if loud <= EngineFlightWatch.loudPieces { look = sound.withUnsafeBufferPointer { maker.look($0, time: start) } } else { loudLooks += 1 }
        let isMoved = tilt.isMoved()
        if isMoved { watch.deviceMoved() }
        let answer = watch.take(look, groundKt: groundKt)
        let rest = answer.pace == .now ? 0 : answer.pace == .soon ? EngineFlightWatch.shortRest : EngineFlightWatch.longRest
        nextLook = start + EngineLook.seconds + rest
        looks += 1
        if answer.isEngine { heardLooks += 1 }
        unheard = answer.isEngine ? 0 : unheard + 1
        restless = answer.isEngine && !(look.spread < EngineLook.maxSpread) ? restless + 1 : 0
        trend.add(look, isSure: answer.isEngine && !answer.isTooQuiet)
        stage = nextStage(answer)
        if answer.isCompared { comparedLooks += 1 }
        assert(comparedLooks <= heardLooks && heardLooks <= looks)
        return Heard(look: look, notice: answer.notice, isMoved: isMoved, isEngine: answer.isEngine)
    }

    private func nextStage(_ answer: EngineWatch.Answer) -> Stage {
        assert(unheard == 0 || restless == 0)
        if unheard >= EngineFlightWatch.unheardLooks { return .unheard }
        if answer.isTooQuiet { return .quiet }
        if answer.isDrop { return .suspicious }
        if watch.state != .settling && restless >= EngineFlightWatch.restlessLooks { return .restless }
        switch watch.state {
        case .settling: return .settling
        case .learning: return .learning
        case .watching: return answer.pace == .now ? .suspicious : .comparing
        }
    }
}
