import Foundation

enum Phase: String, Encodable { case takeoff, climb, cruise, maneuver, descent, pattern, landing }

/// A part of the flight as the pilot wants it: how fast, how fast up or down, and RPM, power and mixture for it.
struct Leg {
    let phase: Phase
    var seconds: Double, kt: Double, fpm: Double, rpm: Double, power: Double, lean: Double

    init(_ phase: Phase, _ seconds: Double, kt: Double, fpm: Double = 0, rpm: Double, power: Double, lean: Double = 0.2) {
        self.phase = phase
        self.seconds = seconds
        self.kt = kt
        self.fpm = fpm
        self.rpm = rpm
        self.power = power
        self.lean = lean
    }
}

/// One flight: the pilot, the air and the airplane, in steps of a tenth of a second. All of it follows from the flight's number. What pilots do, and
/// how often, is an estimate.
final class Flight {
    enum Mission: String, Encodable { case crossCountry = "cross-country", training, pattern }

    let airplane: Airplane, mission: Mission, cockpit: Cockpit, failure: Failure
    private(set) var scenes: [Scene] = []
    var legs: [Leg]
    private(set) var legIndex = 0
    /// The present leg as it was when this step began, and how long it has lasted.
    private(set) var leg: Leg
    private(set) var inLeg = 0.0, time = 0.0
    private var random: SimRandom
    /// What happened in this step, for `--looks`.
    private(set) var events: [String] = []

    // The airplane. The throttle is an RPM: the one at cruise speed with a fixed pitch, and else the one that the governor is set to.
    var throttle: Double, throttleGoal: Double, throttleRate = 800.0, power = 0.1, powerGoal = 0.1, lean = 0.2, leanGoal = 0.2
    private var knots = 0.0, fpm = 0.0
    private(set) var altitude: Double
    /// With a fixed pitch RPM rises with the airspeed, by this share of the share: 3 to 8 RPM a knot at 2,400 RPM and 108 knots.
    private let speedEffect: Double
    /// Carburetor heat costs this share of RPM, and costs so much of it now.
    var carbHeatCost = 0.035, carbHeatUntil = -1.0
    private var carbHeat = 0.0
    /// A healthy governor that never stands quite still, RPM and seconds.
    private let governorSwing: Double, governorPeriod: Double

    // The air: knots, seconds and degrees.
    var turbulence: Double, headwind: Double, heading = 0.0
    /// The cowl flaps are open.
    var airLouder = 1.0
    private var bumpiness = Wander(), gusts = Wander(), lift = Wander(), turning = 0.0
    private var wave = 0.0, wavePeriod = 1.0, waveStart = 0.0, thermals = 0.0
    /// What GPS says, and how wrong it is.
    private(set) var gpsAltitude = 0.0, groundKt = 0.0
    private var altitudeError = Wander(), speedError = Wander()

    // The pilot: when each thing comes next, and until when it lasts.
    private(set) var isCruising = false, wasMoved = false, isOnOneMag = false
    var nextLeaning = Double.infinity, nextMagCheck: Double, nextMove: Double
    private var nextPowerChange: Double, nextCarbHeat = Double.infinity, nextLevel: Double, nextNudge: Double, nextLeanTest: Double
    private var nextWindow: Double, nextRain: Double
    private var heldUntil = -1.0, windowUntil = -1.0, rainUntil = -1.0
    /// Mixtures to come, each with the seconds that it takes to get there. One mag or both, each with the seconds that are left of it.
    var leanings: [(lean: Double, seconds: Double)] = []
    private var magCheck: [(isOneMag: Bool, seconds: Double)] = []
    var isCheckingMags: Bool { !magCheck.isEmpty }
    private let leanOfPeakShare: Double
    /// A healthy engine that coughs now and then.
    private let coughsPerHour: Double
    private var nextCough: Double, coughUntil = -1.0, coughSize = 0.0

    /// nil: one of the scenes does not fit this airplane or mission.
    init?(number: Int, _ airplane: Airplane, _ fault: Fault, _ options: Options) {
        var dice = SimRandom(UInt64(number) &* 104_729 &+ 3)
        let share = dice.uniform(), mission = fault != .none || share < 0.5 ? Mission.crossCountry : share < 0.8 ? .training : .pattern
        guard options.scenes.allSatisfy({ Scene.happens($0, airplane, mission, options) }) else { return nil }
        let airplane = options.scenes.reduce(airplane) { $1.type.changed($0) }
        let cruiseMinutes = fault == .none ? dice.range(25, 60) : fault.takesTime ? 26 : 14
        self.airplane = airplane
        self.mission = mission
        cockpit = Cockpit(airplane, seed: UInt64(number), oddSounds: options.oddSounds)

        // The order of these lines is the order of the random numbers.
        var r = SimRandom(UInt64(number) &* 7_919 &+ 17)
        speedEffect = r.range(0.14, 0.38)
        turbulence = r.pick([0.1, 0.15, 0.25, 0.4, 0.6, 0.9])
        if r.chance(0.15) { wave = r.range(4, 16); wavePeriod = r.range(180, 900) }
        if r.chance(0.35) { thermals = r.range(1.5, 6.5) }
        nextNudge = r.wait(perHour: 3.5)
        nextMagCheck = r.chance(0.06) ? 900 + r.range(0, 1_500) : .infinity
        nextLeanTest = r.chance(0.06) ? 900 + r.range(0, 1_500) : .infinity
        coughsPerHour = r.chance(0.25) ? r.range(0.3, 1.5) : 0
        nextCough = 300 + r.wait(perHour: coughsPerHour)
        _ = r.uniform()         // Nothing needs this number, but without it every flight would be another one than in earlier checks.
        governorSwing = !airplane.isFixedPitch && r.chance(0.2) ? r.range(2, 9) : 0
        governorPeriod = r.range(1.5, 6)
        waveStart = r.range(0, 6.28)
        headwind = 14 * r.gauss()
        altitude = r.range(0, 2_500)
        throttle = airplane.idle
        throttleGoal = airplane.idle
        legs = Flight.plan(airplane, mission, cruiseMinutes: cruiseMinutes, &r)
        leg = legs[0]
        nextPowerChange = 400 + r.wait(perHour: 5)
        nextLevel = 600 + r.wait(perHour: 1.2)
        nextMove = r.wait(perHour: 1.3)
        nextWindow = r.wait(perHour: 0.5)
        nextRain = r.wait(perHour: 0.12)
        if airplane.isCarbureted && r.chance(0.5) { nextCarbHeat = 900 + r.wait(perHour: 3) }
        failure = Failure(fault, airplane, legs, size: &dice, &r)
        cockpit.voicesPerHour = mission == .crossCountry ? r.range(15, 80) : r.range(60, 220)
        random = r

        leanOfPeakShare = options.leanOfPeakShare
        scenes = options.scenes.enumerated().map { place, scene in
            scene.type.init(SimRandom(UInt64(number) &* 524_287 &+ 91 &+ 7_919 * UInt64(place)), strength: options.strength)
        }
        for s in scenes { s.begin(self) }
        begin(legs[0], isFirst: true)
    }

    var isDone: Bool { legIndex >= legs.count || failure.hasStoppedEngine }

    func note(_ event: String) { events.append(event) }

    /// What goes on now, for `--looks`.
    var conditions: [String] {
        let all = [(failure.isOn(time), "FAULT"), (cockpit.isHeld, "in a hand"), (time < windowUntil, "window open"), (time < rainUntil, "rain"),
                   (carbHeat > 0.005, "carburetor heat"), (isOnOneMag, "one mag"), (time < coughUntil, "cough"), (cockpit.isSpeaking, "voice")]
        return all.filter { $0.0 }.map { $0.1 } + cockpit.oddSounds.filter { $0.isOn }.map { $0.about }
    }

    private func begin(_ leg: Leg, isFirst: Bool = false) {
        throttleGoal = airplane.isFixedPitch ? leg.rpm / (1 + speedEffect * (leg.kt - airplane.cruiseKt) / airplane.cruiseKt) : leg.rpm
        throttleRate = airplane.redline * random.range(0.12, 0.7)          // by hand: 1 to 5 s for a big change
        powerGoal = leg.power
        leanGoal = leg.lean
        if isFirst { throttle = throttleGoal; power = leg.power; lean = leg.lean; knots = leg.kt * 0.5 }
        nextLeaning = leg.phase == .cruise && leg.seconds > 200 ? time + random.range(40, 150) : .infinity
        if leg.phase == .pattern && airplane.isCarbureted && airplane.isFixedPitch && random.chance(0.6) { carbHeatUntil = time + leg.seconds }
        if leg.phase == .takeoff { carbHeatUntil = -1 }
    }

    /// RPM at another speed with the throttle where it is.
    func rpm(at kt: Double) -> Double {
        airplane.isFixedPitch ? throttleGoal * (1 + speedEffect * (kt - airplane.cruiseKt) / airplane.cruiseKt) : throttleGoal
    }

    /// Something else for a while, and then the rest of this leg.
    func detour(_ new: [Leg]) {
        var rest = legs[legIndex]
        rest.seconds = max(rest.seconds - inLeg, 90)
        rest.rpm = rpm(at: rest.kt)
        legs[legIndex].seconds = inLeg
        legs.insert(contentsOf: new + [rest], at: legIndex + 1)
    }

    func step() {
        events.removeAll()
        time += Cockpit.step
        inLeg += Cockpit.step
        if inLeg >= legs[legIndex].seconds {
            inLeg = 0
            legIndex += 1
            guard legIndex < legs.count else { return }
            begin(legs[legIndex])
        }
        leg = legs[legIndex]
        isCruising = leg.phase == .cruise && leg.seconds > 200 && inLeg > 60
        setPower()
        setMixture()
        if time >= nextCarbHeat && isCruising { nextCarbHeat = time + random.wait(perHour: 3); carbHeatUntil = time + random.range(12, 60) }
        changeLevel()
        handleDevice()
        testEngine()
        if time >= nextWindow { nextWindow = time + random.wait(perHour: 0.5); windowUntil = time + random.range(20, 200) }
        if time >= nextRain { nextRain = time + random.wait(perHour: 0.12); rainUntil = time + random.range(60, 900) }
        moveLevers()
        for s in scenes { s.fly(self) }
        moveAirplane()
        cockpit.engine.trouble.work = []        // the fault and the scenes say it anew, each of them its share
        failure.act(on: self, &random)
        runEngine()
        for s in scenes { s.disturb(cockpit.engine, self) }
        if failure.hasStoppedEngine { cockpit.engine.trouble.isFiring = false }
    }

    // MARK: the pilot

    private func setPower() {
        guard time >= nextPowerChange else { return }
        nextPowerChange = time + random.wait(perHour: 5)
        guard isCruising else { return }
        let scale = airplane.cruise / 2_400
        if airplane.isFixedPitch {
            throttleGoal += scale * random.range(-70, 70)
        } else if random.chance(0.3) {
            throttleGoal += scale * random.pick([-100, -50, 50, 100])
        }
        powerGoal = min(0.8, max(0.45, powerGoal + random.range(-0.08, 0.08)))
        throttleRate = airplane.redline * random.range(0.02, 0.2)
    }

    /// Leaned until it runs a little rough, and then richer again. One in four stays lean. An injected engine can also be left lean of peak, where
    /// its cylinders differ by up to 12% each way.
    private func setMixture() {
        if time >= nextLeaning && isCruising {
            nextLeaning = time + random.wait(perHour: 1.5) + 300
            let isLeftLeanOfPeak = leanOfPeakShare > 0 && airplane.fuel == .injection && random.chance(leanOfPeakShare)
            let end = isLeftLeanOfPeak ? random.range(1.0, 1.25) : random.chance(0.25) ? 0.8 : random.range(0.3, 0.55)
            leanings = [(random.range(0.9, 1.15), random.range(12, 40)), (end, random.range(3, 8))]
        }
        guard let next = leanings.first else { lean += (leanGoal - lean) * min(1, Cockpit.step / 4); return }
        leanGoal = next.lean
        lean += (next.lean - lean) * min(1, Cockpit.step / max(Cockpit.step, next.seconds / 3))
        if abs(lean - next.lean) < 0.05 { leanings.removeFirst() }
    }

    /// Up or down to another level in the middle of the cruise.
    private func changeLevel() {
        guard time >= nextLevel, isCruising, inLeg + 200 < leg.seconds else { return }
        nextLevel = time + random.wait(perHour: 1.2)
        let isUp = random.chance(0.5), a = airplane
        let change = isUp ? Leg(.climb, random.range(60, 240), kt: a.climbKt * 1.15, fpm: 400, rpm: a.climb, power: 0.85)
            : Leg(.descent, random.range(60, 240), kt: a.cruiseKt * 1.06, fpm: -450, rpm: leg.rpm * (a.isFixedPitch ? 0.97 : 1), power: 0.5)
        let rest = Leg(.cruise, leg.seconds - inLeg, kt: leg.kt, rpm: leg.rpm * random.range(0.98, 1.02), power: leg.power, lean: 0.4)
        legs.insert(contentsOf: [change, rest], at: legIndex + 1)
        legs[legIndex].seconds = inLeg + Cockpit.step
    }

    private func handleDevice() {
        wasMoved = time >= nextMove
        if wasMoved {
            nextMove = time + random.wait(perHour: 1.3)
            let isPickedUp = random.chance(0.35)
            if isPickedUp { heldUntil = time + random.range(8, 50) }
            cockpit.move(same: isPickedUp ? 0.6 : random.range(0, 0.95))
            note(isPickedUp ? "device picked up" : "device moved")
        }
        cockpit.isHeld = time < heldUntil
        if time >= nextNudge {
            nextNudge = time + random.wait(perHour: 3.5)
            cockpit.nudge(same: random.range(0.90, 0.985))
            note("somebody moved")
        }
    }

    /// A few pilots check the mags in cruise, or lean three times until the engine runs rough. And some engines cough.
    private func testEngine() {
        if time >= nextMagCheck && isCruising && inLeg + 300 < leg.seconds {
            nextMagCheck = .infinity
            let seconds = random.range(20, 55)
            magCheck = [(true, seconds), (false, random.range(8, 30)), (true, seconds)]
        }
        if !magCheck.isEmpty {
            magCheck[0].seconds -= Cockpit.step
            if magCheck[0].seconds <= 0 { magCheck.removeFirst() }
        }
        isOnOneMag = magCheck.first?.isOneMag == true && airplane.fuel != .diesel
        if time >= nextLeanTest && isCruising && inLeg + 700 < leg.seconds {
            nextLeanTest = .infinity
            for _ in 0..<3 { leanings += [(random.range(1.0, 1.25), random.range(70, 130)), (0.35, random.range(15, 40))] }
        }
        if time >= nextCough {
            nextCough = time + random.wait(perHour: coughsPerHour)
            coughUntil = time + random.range(0.4, 1.5)
            coughSize = random.range(0.2, 0.9)
        }
    }

    private func moveLevers() {
        let most = throttleRate * Cockpit.step
        throttle += min(max(throttleGoal - throttle, -most), most)
        power += (powerGoal - power) * min(1, Cockpit.step / 1.5)
        carbHeat += ((time < carbHeatUntil ? carbHeatCost : 0) - carbHeat) * min(1, Cockpit.step / 1.2)
    }

    // MARK: the air

    private func moveAirplane() {
        let dt = Cockpit.step, bumps = turbulence * max(0.15, 1 + 0.5 * bumpiness.step(dt, memory: 60, &random))
        let gust = bumps * 5 * gusts.step(dt, memory: 6, &random), rising = wave * sin(waveStart + 2 * .pi * time / wavePeriod)
        knots += (leg.kt - knots) * (1 - exp(-dt / 22))
        let thermal = thermals * lift.step(dt, memory: 45, &random), isAtRunway = leg.phase == .takeoff || leg.phase == .landing
        // Power that is missing costs speed.
        let speed = max(0, knots * (1 - 0.8 * failure.lost) + gust + (leg.phase == .cruise ? rising : 0) + (isAtRunway ? 0 : thermal))
        fpm += (leg.fpm - fpm) * (1 - exp(-dt / 5))
        altitude += fpm / 60 * dt
        turning -= dt
        // The limit is another one in every step, so the next turn comes soon after two minutes.
        if turning < -random.range(120, 900) && leg.phase != .takeoff { turning = random.range(10, 40) }
        if turning > 0 { heading += 3 * dt }
        gpsAltitude = altitude + 9 * altitudeError.step(dt, memory: 25, &random) + 14 * bumps * sin(time / 7)
        groundKt = max(0, speed - headwind * cos(heading * .pi / 180) + 0.7 * speedError.step(dt, memory: 4, &random))
        cockpit.airspeed = speed
        cockpit.cabin.shake = 0.7 + 1.0 * bumps + (leg.phase == .maneuver && leg.power > 0.6 ? 0.5 : 0)
        cockpit.air = pow(max(0.05, speed / airplane.cruiseKt), 2.5) * airLouder
        cockpit.window = time < windowUntil ? 1 : 0
        cockpit.rain = time < rainUntil ? 1 : 0
        cockpit.engine.demand.flutter = 0.35 + 1.6 * bumps
        cockpit.engine.demand.gust = (airplane.isFixedPitch ? 1 : 3.5 * bumps) / airplane.gear
        cockpit.engine.demand.gustLasts = airplane.isFixedPitch ? 3 : 1.5
    }

    // MARK: the engine

    private func runEngine() {
        let engine = cockpit.engine, isCoughing = time < coughUntil
        var rpm = airplane.isFixedPitch ? fixedPitchRPM() : governedRPM()
        if isCoughing { rpm *= 1 - 0.05 * coughSize }
        for s in scenes { rpm = s.rpm(rpm, self) }
        rpm += failure.surge
        if failure.hasStoppedEngine { rpm = airplane.cruise * (airplane.isFixedPitch ? 0.4 : 0.45) }        // the air turns the prop
        engine.demand.rpm = max(rpm, 200)
        engine.demand.power = power * (1 - failure.lost)
        engine.demand.lean = lean
        engine.demand.carbHeat = airplane.isCarbureted ? min(1, carbHeat / carbHeatCost) : 0
        engine.demand.isOnOneMag = isOnOneMag || (failure.fault == .deadMag && failure.isOn(time))
        if !(failure.fault.setsMisses && failure.isOn(time)) { engine.trouble.misses = isCoughing ? coughSize : 0 }
    }

    private func fixedPitchRPM() -> Double {
        // Lean of peak it loses 2 to 4%. With --lop 0 nobody flies there, and leaning costs less.
        let mixture = 1 + 0.008 * min(lean, 0.8) - (leanOfPeakShare > 0 ? 0.10 : 0.03) * max(0, lean - 0.8)
        var rpm = throttle * (1 + speedEffect * (cockpit.airspeed - airplane.cruiseKt) / airplane.cruiseKt) * (1 - 0.003 * altitude / 1_000) * mixture
        rpm *= 1 - failure.lost
        if airplane.isCarbureted { rpm *= 1 - carbHeat }
        if isOnOneMag { rpm *= 0.975 }
        return max(rpm, airplane.idle * 0.9 + 3 * cockpit.airspeed)
    }

    /// The governor holds the RPM that it is set to as long as there is power enough.
    private func governedRPM() -> Double {
        let most = airplane.redline * (0.35 + 0.25 * cockpit.airspeed / airplane.cruiseKt + 1.1 * power * (1 - failure.lost))
        return min(throttle + governorSwing / airplane.gear * sin(2 * .pi * time / governorPeriod), most)
    }

    // MARK: ordinary flights

    private static func plan(_ a: Airplane, _ mission: Mission, cruiseMinutes: Double, _ r: inout SimRandom) -> [Leg] {
        var legs = [Leg(.takeoff, 45, kt: a.climbKt * 0.95, fpm: 400, rpm: a.fullThrottleRPM, power: 1, lean: 0.1)]
        switch mission {
        case .crossCountry:
            legs += climb(a, r.range(240, 1_100), &r)
            legs.append(Leg(.cruise, cruiseMinutes * 60, kt: a.cruiseKt, rpm: a.cruise * r.range(0.95, 1.04), power: r.range(0.55, 0.75), lean: 0.4))
            legs += descent(a, r.range(240, 800), &r) + circuit(a, isLast: true, &r)
        case .training:
            legs += climb(a, r.range(240, 480), &r)
            legs.append(Leg(.cruise, 420, kt: a.cruiseKt, rpm: a.cruise * r.range(0.93, 1), power: 0.6, lean: 0.35))
            for _ in 0..<max(2, Int(cruiseMinutes / 6)) {
                legs += exercise(a, &r)
                legs.append(Leg(.cruise, r.range(150, 420), kt: a.cruiseKt * r.range(0.88, 1), rpm: a.cruise * r.range(0.9, 1),
                                power: r.range(0.5, 0.65), lean: 0.35))
            }
            legs += descent(a, r.range(180, 420), &r) + circuit(a, isLast: true, &r)
        case .pattern:
            let count = max(3, Int(cruiseMinutes / 5))
            legs.append(Leg(.climb, 80, kt: a.climbKt, fpm: 550, rpm: a.climb, power: 0.95))
            for i in 0..<count { legs += circuit(a, isLast: i == count - 1, &r) }
        }
        return legs
    }

    private static func climb(_ a: Airplane, _ seconds: Double, _ r: inout SimRandom) -> [Leg] {
        [Leg(.climb, seconds, kt: a.climbKt * r.range(1, 1.12), fpm: 500, rpm: a.climb, power: a.isFixedPitch ? 0.95 : 0.85, lean: 0.1),
         Leg(.cruise, r.range(25, 70), kt: a.cruiseKt, rpm: a.climb * (a.isFixedPitch ? 1.06 : 1), power: 0.9, lean: 0.1)]
    }

    private static func descent(_ a: Airplane, _ seconds: Double, _ r: inout SimRandom) -> [Leg] {
        [Leg(.descent, seconds, kt: a.cruiseKt * r.range(1, 1.12), fpm: -r.range(350, 700),
             rpm: a.isFixedPitch ? a.cruise * r.range(0.86, 0.98) : a.cruise, power: r.range(0.35, 0.55), lean: 0.25)]
    }

    /// Downwind, base and final, the landing, and a touch-and-go.
    private static func circuit(_ a: Airplane, isLast: Bool, _ r: inout SimRandom) -> [Leg] {
        let landing = [Leg(.pattern, r.range(50, 120), kt: a.climbKt * 1.25, rpm: a.rpm(0.86), power: 0.38),
                       Leg(.pattern, r.range(60, 110), kt: a.climbKt * 1.05, fpm: -500, rpm: a.rpm(0.65, governed: 0.8), power: 0.2),
                       Leg(.landing, r.range(12, 25), kt: a.climbKt * 0.8, fpm: -250, rpm: a.idle * 1.4, power: 0.08)]
        return isLast ? landing : landing + [Leg(.takeoff, 30, kt: a.climbKt * 0.95, fpm: 450, rpm: a.fullThrottleRPM, power: 1, lean: 0.1),
                                             Leg(.climb, r.range(60, 110), kt: a.climbKt, fpm: 550, rpm: a.climb, power: 0.95, lean: 0.1)]
    }

    private static func exercise(_ a: Airplane, _ r: inout SimRandom) -> [Leg] {
        switch r.below(5) {
        case 0:     // slow flight
            return [Leg(.maneuver, 25, kt: a.climbKt * 0.85, rpm: a.rpm(0.66), power: 0.2),
                    Leg(.maneuver, r.range(90, 240), kt: a.climbKt * 0.78, rpm: a.rpm(0.88), power: 0.5)]
        case 1:     // a stall
            return [Leg(.maneuver, r.range(15, 25), kt: a.climbKt * 0.7, rpm: a.idle * 1.5, power: 0.08),
                    Leg(.maneuver, r.range(25, 50), kt: a.climbKt, fpm: 400, rpm: a.climb, power: 0.95)]
        case 2:     // steep turns
            return [Leg(.maneuver, r.range(80, 160), kt: a.cruiseKt * 0.9, rpm: a.cruise * 1.02, power: 0.7)]
        case 3:     // a practice engine failure
            return [Leg(.maneuver, r.range(60, 140), kt: a.climbKt, fpm: -750, rpm: a.idle * 1.6, power: 0.07),
                    Leg(.climb, r.range(90, 200), kt: a.climbKt, fpm: 500, rpm: a.climb, power: 0.95)]
        default: return []
        }
    }
}
