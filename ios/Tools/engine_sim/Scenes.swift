import Foundation

/// A way of flying, a setting or a trouble with GPS that ordinary flights do not have. A scene draws its own random numbers, so the flight is the
/// same one as without it, as far as that is possible. Several can be combined. How far they go is an estimate, and `strength` 1.5 makes it half as
/// much again.
class Scene {
    var random: SimRandom
    let strength: Double
    /// When it does something next. Most of them begin after 8 to 17 minutes.
    var next: Double

    required init(_ random: SimRandom, strength: Double) {
        self.random = random
        self.strength = strength
        next = 500 + self.random.range(0, 500)
    }

    /// Would it change anything on this airplane?
    class func fits(_ a: Airplane) -> Bool { true }
    class func fits(_ a: Airplane, _ options: Options) -> Bool { fits(a) }
    /// The airplane as this scene needs it.
    class func changed(_ a: Airplane) -> Airplane { a }
    /// Before the flight.
    func begin(_ flight: Flight) {}
    /// In each step: after the pilot, after RPM was found, and after everything else that the engine does.
    func fly(_ flight: Flight) {}
    func rpm(_ rpm: Double, _ flight: Flight) -> Double { rpm }
    func disturb(_ engine: EngineSound, _ flight: Flight) {}
    /// What GPS tells the app.
    func gps(_ air: FlightConditions, at time: Double) -> FlightConditions { air }
    /// The app is not running.
    func isAppGone(at time: Double) -> Bool { false }

    static let all: [(name: String, type: Scene.Type)] = [
        ("power-settings", PowerSettings.self), ("manifold-pressure", ManifoldPressure.self), ("restless-governor", RestlessGovernor.self),
        ("throttle-steps", ThrottleSteps.self), ("descent-steps", DescentSteps.self), ("slow-climb", SlowClimb.self), ("loiter", Loiter.self),
        ("slow-leaning", SlowLeaning.self), ("porpoising", Porpoising.self), ("mountain-wave", MountainWave.self),
        ("carb-heat", CarbHeat.self), ("uneven-carb-heat", UnevenCarbHeat.self), ("mixture-changes", MixtureChanges.self),
        ("mag-checks", MagChecks.self), ("tank-runs-dry", TankRunsDry.self), ("fuel-pump", FuelPump.self), ("fuel-injection", FuelInjection.self),
        ("rough-engine", RoughEngine.self), ("gets-smoother", GetsSmoother.self), ("gets-rougher", GetsRougher.self),
        ("prop-imbalance", PropImbalance.self),
        ("long-flight", LongFlight.self), ("airwork", Airwork.self), ("towing", Towing.self), ("skydivers", Skydivers.self), ("glides", Glides.self),
        ("level-at-low-power", LevelAtLowPower.self), ("formation", Formation.self), ("rough-air", RoughAir.self),
        ("strong-wind", StrongWind.self),
        ("gps-lost", GPSLost.self), ("gps-jumps", GPSJumps.self), ("gps-trouble", GPSTrouble.self), ("wrong-height", WrongHeight.self),
        ("device-moves", DeviceMoves.self), ("other-app", OtherApp.self), ("late-start", LateStart.self),
    ]
    /// These wait for a cruise, and a flight that stays in the pattern has none.
    private static let inCruise: Set = [
        "power-settings", "manifold-pressure", "throttle-steps", "descent-steps", "slow-climb", "loiter", "slow-leaning", "porpoising", "mountain-wave",
        "carb-heat", "mixture-changes", "mag-checks", "glides", "level-at-low-power", "formation", "rough-air",
    ]
    /// These are in a flight or not: `strength` changes nothing in them.
    static let withoutStrength: Set = [
        "slow-climb", "loiter", "mag-checks", "tank-runs-dry", "fuel-pump", "fuel-injection", "long-flight", "airwork", "towing", "skydivers", "glides",
        "level-at-low-power", "gps-lost", "gps-jumps", "gps-trouble", "device-moves", "other-app", "late-start",
    ]

    /// Does something of it happen on this airplane, in such a flight?
    static func happens(_ scene: (name: String, type: Scene.Type), _ a: Airplane, _ mission: Flight.Mission, _ options: Options) -> Bool {
        let isLeftOut = scene.name == "long-flight" ? mission != .crossCountry : mission == .pattern && inCruise.contains(scene.name)
        return !isLeftOut && scene.type.fits(a, options)
    }
}

// MARK: - power, with a constant-speed prop

/// A new RPM and a new manifold pressure every few minutes.
class PowerSettings: Scene {
    override class func fits(_ a: Airplane) -> Bool { !a.isFixedPitch }

    override func fly(_ flight: Flight) {
        let a = flight.airplane, scale = a.cruise / 2_400
        guard flight.isCruising, flight.time >= next else { return }
        next = flight.time + random.range(100, 420) / strength
        if random.chance(0.75) {
            flight.throttleGoal = min(a.redline, (a.cruise * random.range(0.88, 1.07) / (50 * scale)).rounded() * 50 * scale)
        }
        setPower(flight, random.range(0.45, 0.8), propDB: 2.5 * random.gauss())
        flight.throttleRate = a.redline * random.range(0.02, 0.2)
    }

    /// At another power the blades stand at another angle, and the prop sounds different.
    func setPower(_ flight: Flight, _ power: Double, propDB: Double) {
        flight.powerGoal = power
        flight.legs[flight.legIndex].kt = flight.airplane.cruiseKt * pow(power / 0.65, 0.35)
        flight.cockpit.engine.demand.propShift = propDB
        flight.note(String(format: "%.0f RPM at %.0f%%", flight.throttleGoal, 100 * power))
    }
}

/// The same RPM, and another manifold pressure every few minutes.
final class ManifoldPressure: PowerSettings {
    override func fly(_ flight: Flight) {
        guard flight.isCruising, flight.time >= next else { return }
        next = flight.time + random.range(150, 600) / strength
        setPower(flight, flight.powerGoal > 0.62 ? random.range(0.42, 0.55) : random.range(0.7, 0.85), propDB: 4 * random.gauss())
    }
}

/// The governor hunts by 4 to 16 RPM for some minutes, rests and hunts again.
final class RestlessGovernor: Scene {
    private var isHunting = false, swing = 0.0, period = 1.0

    override class func fits(_ a: Airplane) -> Bool { !a.isFixedPitch }

    override func fly(_ flight: Flight) {
        guard flight.time >= next else { return }
        isHunting.toggle()
        next = flight.time + (isHunting ? random.range(120, 900) : random.range(300, 900))
        if isHunting { swing = random.range(4, 16) * strength / flight.airplane.gear; period = random.range(1.2, 5) }
        flight.note(isHunting ? "the governor hunts" : "the governor is still")
    }

    override func rpm(_ rpm: Double, _ flight: Flight) -> Double { isHunting ? rpm + swing * sin(2 * .pi * flight.time / period) : rpm }
}

// MARK: - power, with a fixed pitch

/// Three to six small steps back with a minute or three between them, some minutes at the lower power, and up again.
class ThrottleSteps: Scene {
    private var throttle = 0.0, kt = 0.0, power = 0.0, size = 0.0, pause = 0.0, back = 0.0
    private var left = 0

    /// Of the constant-speed props only those that are entered as fixed: their pilots lower RPM with the other lever.
    override class func fits(_ a: Airplane, _ options: Options) -> Bool { a.isFixedPitch != options.wrongDetails.contains(.pitch) }

    override func fly(_ flight: Flight) {
        guard flight.isCruising, flight.time >= next else { return }
        if throttle == 0 {
            throttle = flight.throttleGoal
            kt = flight.leg.kt
            power = flight.powerGoal
            left = 3 + random.below(4)
            size = random.range(0.010, 0.026) * strength
            pause = random.range(50, 190)
            back = 0
        }
        if left > 0 {
            left -= 1
            back += size * random.range(0.7, 1.3)
            set(flight, throttle * (1 - back), kt * (1 - 1.1 * back), power * (1 - 2.5 * back))
            next = flight.time + (left > 0 ? pause * random.range(0.7, 1.3) : random.range(300, 900))
        } else {
            set(flight, throttle, kt, power)
            throttle = 0
            next = flight.time + random.range(500, 900)
        }
        flight.throttleRate = flight.airplane.redline * random.range(0.02, 0.1)
    }

    private func set(_ flight: Flight, _ throttle: Double, _ kt: Double, _ power: Double) {
        flight.throttleGoal = throttle
        flight.legs[flight.legIndex].kt = kt
        flight.powerGoal = power
        flight.note(String(format: "throttle to %.0f RPM", throttle))
    }
}

/// The same in a slow descent.
final class DescentSteps: ThrottleSteps {
    private var isDescending = false

    override class func fits(_ a: Airplane, _ options: Options) -> Bool { a.isFixedPitch }

    override func fly(_ flight: Flight) {
        guard !isDescending, flight.isCruising, flight.time >= next else { super.fly(flight); return }
        isDescending = true
        let leg = flight.leg
        flight.detour([Leg(.cruise, random.range(600, 1_200), kt: leg.kt * 1.03, fpm: -random.range(80, 190), rpm: leg.rpm,
                           power: leg.power, lean: 0.3)])
        next = flight.time + 120
        flight.note("slow descent")
    }
}

/// For the scenes that need a prop of fixed pitch.
class FixedPitchScene: Scene {
    override class func fits(_ a: Airplane) -> Bool { a.isFixedPitch }
}

/// To a higher level with the throttle where it is.
final class SlowClimb: FixedPitchScene {
    override func fly(_ flight: Flight) {
        guard flight.isCruising, flight.time >= next else { return }
        let kt = flight.leg.kt * random.range(0.90, 0.97)
        next = flight.time + 1_800
        flight.detour([Leg(.cruise, random.range(480, 1_200), kt: kt, fpm: random.range(110, 260), rpm: flight.rpm(at: kt),
                           power: flight.leg.power, lean: 0.25)])
        flight.note("slow climb")
    }
}

/// Flaps and less speed for some minutes, with the throttle where it is.
final class Loiter: FixedPitchScene {
    override func fly(_ flight: Flight) {
        guard flight.isCruising, flight.time >= next else { return }
        let kt = flight.airplane.climbKt * random.range(0.95, 1.15)
        next = flight.time + random.range(1_100, 1_900)
        flight.detour([Leg(.cruise, random.range(240, 800), kt: kt, rpm: flight.rpm(at: kt), power: flight.leg.power, lean: 0.3)])
        flight.note("slower, with flaps")
    }
}

/// Slowly leaned until RPM falls, and left there for 15 minutes.
final class SlowLeaning: FixedPitchScene {
    private var isLeaning = false, began = 0.0, seconds = 0.0, from = 0.0, to = 0.0

    override func fly(_ flight: Flight) {
        guard flight.isCruising else { return }
        if flight.time >= next {
            isLeaning = true
            next = .infinity
            began = flight.time
            seconds = random.range(100, 360)
            from = flight.lean
            to = random.range(0.9, 1.25) * strength
            flight.nextLeaning = .infinity
            flight.note("slow leaning")
        }
        guard isLeaning else { return }
        flight.leanings = []
        flight.leanGoal = from + (to - from) * min(1, (flight.time - began) / seconds)
        guard flight.time > began + seconds + 900 else { return }
        isLeaning = false
        next = flight.time + 300
        flight.leanGoal = 0.4
    }
}

/// The autopilot hunts for its altitude, and the speed swings with it.
final class Porpoising: FixedPitchScene {
    private var isHunting = false, kt = 0.0, swing = 0.0, period = 1.0

    override func fly(_ flight: Flight) {
        guard flight.isCruising else { return }
        if flight.time >= next {
            isHunting.toggle()
            next = flight.time + random.range(200, 700)
            swing = random.range(0.1, 0.4) * strength
            period = random.range(25, 70)
            if isHunting { kt = flight.leg.kt } else { flight.legs[flight.legIndex].kt = kt }
            flight.note(isHunting ? "porpoising" : "steady again")
        }
        if isHunting { flight.legs[flight.legIndex].kt = kt * (1 + swing * sin(2 * .pi * flight.time / period)) }
    }
}

/// Long up and down drafts behind mountains: the altitude is held, the speed comes and goes, and so does the wind.
final class MountainWave: FixedPitchScene {
    private var isOn = false, began = 0.0, period = 1.0, swing = 0.0, kt = 0.0, headwind = 0.0, windShare = 0.0, times = 0

    override func fly(_ flight: Flight) {
        guard flight.isCruising else { return }
        if !isOn && flight.time >= next {
            isOn = true
            began = flight.time
            period = random.range(420, 1_200)
            swing = random.range(0.10, 0.28) * strength
            kt = flight.leg.kt
            headwind = flight.headwind
            windShare = random.range(-0.4, 1.1)
            times = 2 + random.below(3)
            flight.note("into the wave")
        }
        guard isOn else { return }
        let slower = swing * (1 - cos(2 * .pi * (flight.time - began) / period)) / 2
        flight.legs[flight.legIndex].kt = kt * (1 - slower)
        flight.headwind = headwind - windShare * slower * kt * (cos(flight.heading * .pi / 180) >= 0 ? 1 : -1)
        guard flight.time - began >= Double(times) * period else { return }
        isOn = false
        next = flight.time + random.range(400, 1_000)
        flight.legs[flight.legIndex].kt = kt
        flight.headwind = headwind
        flight.note("out of the wave")
    }
}

// MARK: - heat, mixture, mags and fuel

/// Carburetor heat for 3 to 10 minutes, not only for a check.
class CarbHeat: Scene {
    override class func fits(_ a: Airplane) -> Bool { a.isCarbureted }

    override func fly(_ flight: Flight) {
        guard flight.time >= next, flight.leg.phase == .cruise || flight.leg.phase == .descent else { return }
        flight.carbHeatCost = random.range(0.02, 0.06) * strength
        flight.carbHeatUntil = flight.time + random.range(180, 600)
        next = flight.carbHeatUntil + random.range(240, 700)
        flight.leanGoal = max(0, flight.leg.lean - 0.15)
        flight.note("carburetor heat on")
    }
}

/// The same, and warm air mixes in another way: every cylinder gets another share of the fuel.
final class UnevenCarbHeat: CarbHeat {
    private var shares: [Double] = []

    override func begin(_ flight: Flight) { shares = (0..<flight.airplane.cylinders).map { _ in 0.08 * strength * random.gauss() } }

    override func disturb(_ engine: EngineSound, _ flight: Flight) {
        guard flight.time < flight.carbHeatUntil else { return }
        engine.trouble.weaken(shares.map { max(0, 1 + $0) })
    }
}

/// Rich, best power, lean of peak and back.
final class MixtureChanges: Scene {
    override func fly(_ flight: Flight) {
        guard flight.isCruising, flight.time >= next, flight.leanings.isEmpty else { return }
        next = flight.time + random.range(240, 720) / strength
        flight.nextLeaning = .infinity
        let fuel = flight.airplane.fuel, leanest = fuel == .injection ? random.range(1.0, 1.25) : random.range(0.75, 0.95)
        flight.leanGoal = fuel == .diesel ? 0.2 : flight.lean > 0.6 ? random.range(0, 0.3) : random.pick([leanest, leanest, 0.05, 0.45])
        flight.note("another mixture")
    }
}

/// A mag check in cruise every 10 to 20 minutes.
final class MagChecks: Scene {
    override class func fits(_ a: Airplane) -> Bool { a.fuel != .diesel }

    override func fly(_ flight: Flight) {
        guard flight.time >= next, flight.nextMagCheck == .infinity, !flight.isCheckingMags else { return }
        flight.nextMagCheck = flight.time
        next = flight.time + random.range(600, 1_200)
    }
}

/// One tank runs dry and the other one is selected: the engine stumbles for some seconds, up to three times.
final class TankRunsDry: Scene {
    private var left = 0, from = 0.0, until = -1.0, size = 0.0

    override func fly(_ flight: Flight) {
        let t = flight.time
        if t >= next && flight.leg.phase != .takeoff && flight.leg.phase != .landing {
            left = 1 + random.below(3)
            next = .infinity
            from = t
            until = t + random.range(2, 9)
            size = random.range(0.15, 0.9)
            flight.note("a tank runs dry")
        }
        guard left > 0 && t > until else { return }
        left -= 1
        if left > 0 {
            from = t + random.range(2, 12)
            until = from + random.range(1, 3)
            size *= 0.5
        } else {
            size = 0
            next = t + random.range(900, 2_400)
        }
    }

    private func stumbles(_ time: Double) -> Bool { size > 0 && time >= from && time <= until }

    override func rpm(_ rpm: Double, _ flight: Flight) -> Double {
        stumbles(flight.time) ? rpm * (1 - (flight.airplane.isFixedPitch ? 0.4 : 0.15) * size) : rpm
    }

    override func disturb(_ engine: EngineSound, _ flight: Flight) {
        if stumbles(flight.time) { engine.trouble.misses = max(engine.trouble.misses, size) }
    }
}

/// The fuel pump hums for some minutes, and with half of its changes the cowl flaps open or close.
final class FuelPump: Scene {
    private var isOpen = false

    override func begin(_ flight: Flight) {
        let hertz = random.range(70, 420), levels = [(-22.0, -8.0), (-30, -14), (-34, -18)]
        flight.cockpit.motor = levels.enumerated().map { i, level in
            Cockpit.Hum(hertz: Double(i + 1) * hertz, level: EngineSound.beat * amplitude(random.range(level.0, level.1)), phase: random.uniform())
        }
    }

    override func fly(_ flight: Flight) {
        guard flight.time >= next else { return }
        flight.cockpit.isMotorOn.toggle()
        next = flight.time + (flight.cockpit.isMotorOn ? random.range(40, 400) : random.range(200, 700))
        flight.note(flight.cockpit.isMotorOn ? "fuel pump on" : "fuel pump off")
        guard random.chance(0.5) else { return }
        isOpen.toggle()
        flight.airLouder = isOpen ? 1.35 : 1
        flight.cockpit.nudge(same: random.range(0.975, 0.995))
    }
}

/// Airplanes with a fixed pitch and fuel injection instead of a carburetor, as a Cessna 172S.
final class FuelInjection: Scene {
    override class func fits(_ a: Airplane) -> Bool { a.isFixedPitch && a.isCarbureted && a.gear == 1 && !a.isRadial }

    override class func changed(_ a: Airplane) -> Airplane {
        var a = a
        a.fuel = .injection
        return a
    }
}

// MARK: - the engine and the prop

/// It runs rough from the start: two cylinders do less, and some firings fail.
final class RoughEngine: Scene {
    private var work: [Double] = [], misses = 0.0

    override func begin(_ flight: Flight) {
        let engine = flight.cockpit.engine, a = random.below(flight.airplane.cylinders), b = random.below(flight.airplane.cylinders)
        work = [Double](repeating: 1, count: flight.airplane.cylinders)
        work[a] *= random.range(0.70, 0.90)
        work[b] *= random.range(0.8, 1.0)
        misses = random.range(0.002, 0.015) * strength
        engine.unevenness *= random.range(1.2, 2)
    }

    override func disturb(_ engine: EngineSound, _ flight: Flight) {
        engine.trouble.weaken(work)
        engine.trouble.misses = max(engine.trouble.misses, misses)
    }
}

/// It runs rough after takeoff and gets smooth within some minutes, as it warms up.
class GetsSmoother: Scene {
    private var shares: [Double] = [], misses = 0.0, seconds = 1.0

    override func begin(_ flight: Flight) {
        let size = random.range(0.06, 0.16) * strength
        shares = (0..<flight.airplane.cylinders).map { _ in size * random.gauss() }
        misses = random.range(0, 0.02) * strength
        seconds = random.range(300, 600)
    }

    /// 1: as rough as it gets.
    func roughness(_ share: Double) -> Double { share }

    override func disturb(_ engine: EngineSound, _ flight: Flight) {
        let now = roughness(exp(-flight.time / seconds))
        engine.trouble.weaken(shares.map { max(0, 1 + $0 * now) })
        engine.trouble.misses = max(engine.trouble.misses, misses * now)
    }
}

/// The other way round.
final class GetsRougher: GetsSmoother {
    override func roughness(_ share: Double) -> Double { 1 - share }
}

/// The blades are not in balance: a tone once a turn of the prop.
final class PropImbalance: Scene {
    override func begin(_ flight: Flight) {
        let size = random.range(0.12, 0.30) * strength
        flight.cockpit.engine.blades = flight.cockpit.engine.blades.indices.map { 1 + ($0 % 2 == 0 ? 1 : -1) * size * random.range(0.6, 1.2) }
    }
}

// MARK: - other flights and other air

/// Four to seven times as long a cruise.
final class LongFlight: Scene {
    override func begin(_ flight: Flight) {
        for i in flight.legs.indices where flight.legs[i].phase == .cruise && flight.legs[i].seconds > 200 {
            flight.legs[i].seconds *= random.range(4, 7)
        }
    }
}

/// An hour of maneuvers, one after the other.
final class Airwork: Scene {
    override func begin(_ flight: Flight) {
        let a = flight.airplane, v = a.cruiseKt, vy = a.climbKt
        var legs = [Leg(.takeoff, 45, kt: vy * 0.95, fpm: 400, rpm: a.fullThrottleRPM, power: 1, lean: 0.1),
                    Leg(.climb, random.range(240, 480), kt: vy, fpm: 500, rpm: a.climb, power: 0.95, lean: 0.1),
                    Leg(.cruise, random.range(240, 420), kt: v * 0.95, rpm: a.cruise * 0.96, power: 0.6, lean: 0.3)]
        for _ in 0..<(8 + random.below(8)) {
            legs += maneuver(a, v, vy)
            guard random.chance(0.6) else { continue }
            legs.append(Leg(.cruise, random.range(60, 300), kt: v * random.range(0.88, 1), rpm: a.cruise * random.range(0.9, 1),
                            power: random.range(0.5, 0.65), lean: 0.3))
        }
        flight.legs = legs + [Leg(.descent, random.range(180, 420), kt: v, fpm: -500, rpm: a.rpm(0.9), power: 0.45, lean: 0.25),
                              Leg(.pattern, 90, kt: vy, fpm: -450, rpm: a.rpm(0.65, governed: 0.8), power: 0.2),
                              Leg(.landing, 20, kt: vy * 0.8, fpm: -200, rpm: a.idle * 1.4, power: 0.08)]
    }

    private func maneuver(_ a: Airplane, _ v: Double, _ vy: Double) -> [Leg] {
        switch random.below(8) {
        case 0:     // chandelles
            return (0..<(1 + random.below(3))).flatMap { _ in
                [Leg(.maneuver, random.range(28, 45), kt: vy * 0.75, fpm: 900, rpm: a.climb, power: 0.95, lean: 0.15),
                 Leg(.cruise, random.range(50, 100), kt: v * 0.95, rpm: a.cruise * 0.96, power: 0.6)]
            }
        case 1:     // lazy eights: the throttle stays, and speed and RPM go up and down
            return (0..<(6 + 2 * random.below(4))).map { i in
                let isUp = i % 2 == 0, kt = isUp ? vy * 0.8 : v * 1.05
                return Leg(.maneuver, random.range(16, 24), kt: kt, fpm: isUp ? 900 : -900, rpm: a.rpm(0.94 + 0.22 * (kt / v - 0.95)), power: 0.6)
            }
        case 2:     // a steep spiral at idle
            return [Leg(.maneuver, random.range(60, 120), kt: vy * 1.1, fpm: -1_100, rpm: a.idle * 1.6, power: 0.06),
                    Leg(.climb, random.range(90, 200), kt: vy, fpm: 500, rpm: a.climb, power: 0.95, lean: 0.1)]
        case 3:     // slow flight, and a stall out of it
            return [Leg(.maneuver, 25, kt: vy * 0.85, rpm: a.rpm(0.66), power: 0.2),
                    Leg(.maneuver, random.range(120, 300), kt: vy * 0.75, rpm: a.rpm(0.88), power: 0.5),
                    Leg(.maneuver, random.range(12, 20), kt: vy * 0.65, rpm: a.idle * 1.5, power: 0.08),
                    Leg(.maneuver, random.range(25, 50), kt: vy, fpm: 500, rpm: a.climb, power: 0.95)]
        case 4:     // steep turns, with more power in the turn
            return (0..<2).flatMap { _ in
                [Leg(.maneuver, random.range(35, 60), kt: v * 0.88, rpm: a.rpm(1.01), power: 0.72),
                 Leg(.cruise, random.range(15, 60), kt: v * 0.92, rpm: a.cruise * 0.95, power: 0.58)]
            }
        case 5:     // power-on stalls
            return (0..<(1 + random.below(3))).flatMap { _ in
                [Leg(.maneuver, random.range(15, 25), kt: vy * 0.8, rpm: a.idle * 1.8, power: 0.1),
                 Leg(.maneuver, random.range(15, 25), kt: vy * 0.6, fpm: 500, rpm: a.climb * (a.isFixedPitch ? 0.94 : 1), power: 0.9),
                 Leg(.maneuver, random.range(20, 40), kt: vy * 1.1, fpm: 100, rpm: a.climb, power: 0.95)]
            }
        case 6:     // an approach and a go-around
            return [Leg(.pattern, random.range(60, 120), kt: vy * 1.2, rpm: a.rpm(0.86), power: 0.38),
                    Leg(.pattern, random.range(60, 110), kt: vy, fpm: -500, rpm: a.rpm(0.65, governed: 0.9), power: 0.2),
                    Leg(.climb, random.range(100, 220), kt: vy, fpm: 550, rpm: a.fullThrottleRPM, power: 0.98, lean: 0.05)]
        default:    // a practice engine failure
            return [Leg(.maneuver, random.range(60, 160), kt: vy, fpm: -750, rpm: a.idle * 1.6, power: 0.07),
                    Leg(.climb, random.range(90, 240), kt: vy, fpm: 500, rpm: a.climb, power: 0.95, lean: 0.1)]
        }
    }
}

/// A glider or a banner behind: full power at little speed for ten minutes, down fast, and again, three to five times.
final class Towing: Scene {
    override class func fits(_ a: Airplane) -> Bool { a.climbKt <= 90 && !a.isTurbo && a.cylinders < 7 }

    override func begin(_ flight: Flight) {
        let a = flight.airplane, vy = a.climbKt
        flight.legs = (0..<(3 + random.below(3))).flatMap { _ in
            [Leg(.takeoff, 50, kt: vy * 0.85, fpm: 250, rpm: a.isFixedPitch ? a.climb * 0.97 : a.redline, power: 1, lean: 0.05),
             Leg(.climb, random.range(300, 780), kt: vy * 0.9, fpm: 350, rpm: a.climb * (a.isFixedPitch ? 0.98 : 1), power: 0.97, lean: 0.05),
             Leg(.cruise, random.range(20, 60), kt: vy, rpm: a.cruise * 0.92, power: 0.55, lean: 0.1),
             Leg(.descent, random.range(120, 260), kt: a.cruiseKt * 1.05, fpm: -1_100, rpm: a.cruise * 0.85, power: 0.3, lean: 0.1),
             Leg(.pattern, random.range(60, 100), kt: vy, fpm: -500, rpm: a.rpm(0.65, governed: 0.85), power: 0.2),
             Leg(.landing, random.range(15, 25), kt: vy * 0.75, fpm: -200, rpm: a.idle * 1.4, power: 0.08)]
        }
    }
}

/// Up with skydivers for twenty minutes, slow for the jump, and down fast.
final class Skydivers: Scene {
    private static let airplanes = ["O-320 C172", "O-360 PA-28", "O-300 C172", "O-470 C182", "IO-540"]
    override class func fits(_ a: Airplane) -> Bool { airplanes.contains(a.name) }

    override func begin(_ flight: Flight) {
        let a = flight.airplane, vy = a.climbKt
        flight.legs = (0..<(1 + random.below(2))).flatMap { _ in
            [Leg(.takeoff, 45, kt: vy * 0.95, fpm: 400, rpm: a.fullThrottleRPM, power: 1, lean: 0.05),
             Leg(.climb, random.range(900, 1_500), kt: vy * 1.02, fpm: 450, rpm: a.climb, power: 0.92, lean: 0.25),
             Leg(.cruise, random.range(120, 240), kt: vy, rpm: a.rpm(0.88, governed: 0.95), power: 0.45),
             Leg(.descent, random.range(300, 480), kt: a.cruiseKt * 1.12, fpm: -1_500, rpm: a.rpm(0.92, governed: 0.9), power: 0.3, lean: 0.15),
             Leg(.pattern, 90, kt: vy, fpm: -500, rpm: a.rpm(0.65, governed: 0.85), power: 0.2),
             Leg(.landing, 20, kt: vy * 0.8, fpm: -200, rpm: a.idle * 1.4, power: 0.08)]
        }
    }
}

/// Long glides at idle, with the engine cleared every minute, and back up.
final class Glides: Scene {
    override func fly(_ flight: Flight) {
        guard flight.isCruising, flight.time >= next else { return }
        let a = flight.airplane
        var legs: [Leg] = []
        for _ in 0..<(2 + random.below(5)) {
            legs.append(Leg(.maneuver, random.range(45, 100), kt: a.climbKt, fpm: -random.range(600, 900), rpm: a.idle * 1.6, power: 0.06))
            guard random.chance(0.7) else { continue }
            legs.append(Leg(.maneuver, random.range(4, 9), kt: a.climbKt * 1.05, fpm: -300, rpm: a.rpm(0.85), power: 0.5))
        }
        legs.append(Leg(.climb, random.range(120, 420), kt: a.climbKt * 1.05, fpm: 500, rpm: a.climb, power: 0.95, lean: 0.1))
        legs.append(Leg(.cruise, random.range(25, 70), kt: a.cruiseKt, rpm: a.climb * (a.isFixedPitch ? 1.06 : 1), power: 0.9, lean: 0.1))
        flight.detour(legs)
        next = flight.time + legs.reduce(0) { $0 + $1.seconds } + random.range(400, 1_000)
        flight.note("glide")
    }
}

/// Level with the throttle well back, in a hold or while slowing down, or at idle and carried by rising air.
final class LevelAtLowPower: Scene {
    override func fly(_ flight: Flight) {
        guard flight.isCruising, flight.time >= next else { return }
        let a = flight.airplane, isIdle = random.chance(0.35), seconds = isIdle ? random.range(60, 240) : random.range(180, 720)
        let share = random.range(0.62, 0.82), kt = a.climbKt * random.range(0.95, 1.2)
        let rpm = isIdle ? a.idle * 1.6 : a.isFixedPitch ? a.cruise * share : a.cruise * random.range(0.82, 1)
        // With a fixed pitch, power goes with the third power of RPM.
        flight.detour([Leg(.cruise, seconds, kt: kt, rpm: rpm, power: isIdle ? 0.06 : share * share * share * 0.7, lean: 0.3)])
        next = flight.time + seconds + random.range(400, 1_000)
        flight.note(String(format: "level at %.0f RPM", rpm))
    }
}

/// Behind another airplane the throttle never rests, for 5 to 15 minutes.
final class Formation: Scene {
    private var isOn = false, until = 0.0, nextMove = 0.0, size = 0.0, throttle = 0.0, power = 0.0

    override func fly(_ flight: Flight) {
        let t = flight.time, isFixedPitch = flight.airplane.isFixedPitch
        guard flight.isCruising else { return }
        if !isOn && t >= next {
            isOn = true
            until = t + random.range(300, 900)
            throttle = flight.throttleGoal
            power = flight.powerGoal
            size = random.range(0.01, 0.035) * strength
            nextMove = t
            flight.note("in formation")
        }
        if isOn && t >= until {
            isOn = false
            next = t + random.range(400, 900)
            flight.throttleGoal = throttle
            flight.powerGoal = power
            flight.note("alone again")
        }
        guard isOn, t >= nextMove else { return }
        nextMove = t + random.range(1, 5)
        let move = size * max(-2.5, min(2.5, random.gauss()))
        if isFixedPitch { flight.throttleGoal = throttle * (1 + move) }
        flight.powerGoal = power * (1 + (isFixedPitch ? 2.5 : 5) * move)
        flight.throttleRate = flight.airplane.redline * random.range(0.02, 0.1)
    }
}

/// Rough air for 8 to 20 minutes or more, and the power is reduced for it in one to three steps.
final class RoughAir: Scene {
    private var until = 0.0, usual = 0.0

    override func fly(_ flight: Flight) {
        let a = flight.airplane, leg = flight.leg
        if flight.time >= until && usual > 0 { flight.turbulence = usual; usual = 0 }
        guard flight.isCruising, flight.time >= next else { return }
        let seconds = random.range(480, 1_200), steps = 1 + random.below(3), kt = random.range(0.80, 0.9)
        let rpm = a.isFixedPitch ? random.range(0.86, 0.94) : random.pick([1, 0.96, 0.92])
        let legs = (1...steps).map { i in
            let done = Double(i) / Double(steps)
            return Leg(.cruise, i == steps ? seconds : random.range(60, 160), kt: leg.kt * (1 - done * (1 - kt)),
                       rpm: leg.rpm * (1 - done * (1 - rpm)), power: leg.power * (1 - done * 0.3), lean: 0.3)
        }
        flight.detour(legs)
        usual = flight.turbulence
        flight.turbulence = random.range(0.7, 1.4) * strength
        until = flight.time + legs.reduce(0) { $0 + $1.seconds }
        next = until + random.range(400, 1_200)
        flight.note("rough air")
    }
}

/// Half to almost all of the airspeed as wind: out against it, and after half of the flight back with it.
final class StrongWind: Scene {
    private var turn: Double?

    override class func fits(_ a: Airplane) -> Bool { a.cruiseKt <= 118 }
    override func begin(_ flight: Flight) { flight.headwind = flight.airplane.cruiseKt * random.range(0.45, 0.95) * strength }

    override func fly(_ flight: Flight) {
        let half = turn ?? flight.legs.reduce(0) { $0 + $1.seconds } / 2
        turn = half
        flight.heading = (flight.time < half ? 0 : 180) + 25 * sin(flight.time / 200)
    }
}

// MARK: - GPS and the app

/// Now and then GPS gives nothing, no altitude, or no speed, for 1 to 8 minutes.
class GPSLost: Scene {
    enum Trouble { case nothing, noAltitude, noSpeed, wrongAltitude, wrongSpeed, frozenAltitude }

    private var trouble = Trouble.nothing, until = -1.0, error = 0.0, frozen = FlightConditions()
    var troubles: [Trouble] { [.nothing, .noAltitude, .noSpeed] }
    var pause: (Double, Double) { (120, 700) }

    override func begin(_ flight: Flight) { next = random.range(60, 400) }

    override func gps(_ air: FlightConditions, at time: Double) -> FlightConditions {
        if time >= next {
            next = .infinity
            trouble = random.pick(troubles)
            switch trouble {
            case .nothing, .noAltitude, .noSpeed: until = time + random.range(60, 480)
            case .frozenAltitude: until = time + random.range(60, 300)
            case .wrongAltitude, .wrongSpeed: until = time + random.range(8, 90)
            }
            error = (random.chance(0.5) ? 1 : -1) * random.range(150, 900)
            frozen = air
        }
        if time > until && next == .infinity { next = time + random.range(pause.0, pause.1) }
        return time <= until ? disturbed(air) : air
    }

    private func disturbed(_ air: FlightConditions) -> FlightConditions {
        var air = air
        switch trouble {
        case .nothing: return FlightConditions()
        case .noAltitude: (air.altitudeFt, air.heightFt) = (nil, nil)
        case .noSpeed: air.groundKt = nil
        case .wrongAltitude: (air.altitudeFt, air.heightFt) = (air.altitudeFt.map { $0 + error }, air.heightFt.map { $0 + error })
        case .wrongSpeed: air.groundKt = air.groundKt.map { max(0, $0 + 0.1 * error) }
        case .frozenAltitude: (air.altitudeFt, air.heightFt) = (frozen.altitudeFt, frozen.heightFt)
        }
        return air
    }
}

/// Now and then the altitude is wrong by 150 to 900 ft, the speed by 15 to 90 knots, or the altitude stands still.
final class GPSJumps: GPSLost {
    override var troubles: [Trouble] { [.wrongAltitude, .wrongAltitude, .wrongSpeed, .frozenAltitude] }
    override var pause: (Double, Double) { (60, 400) }
}

/// All of these.
final class GPSTrouble: GPSLost {
    override var troubles: [Trouble] { [.nothing, .noAltitude, .noSpeed, .wrongAltitude, .wrongAltitude, .wrongSpeed, .frozenAltitude] }
}

/// The height above the ground is wrong by up to 900 ft for the whole flight.
final class WrongHeight: Scene {
    private var error = 0.0

    override func begin(_ flight: Flight) { error = random.range(-900, 900) * strength }

    override func gps(_ air: FlightConditions, at time: Double) -> FlightConditions {
        var air = air
        air.heightFt = air.heightFt.map { $0 + error }
        return air
    }
}

/// The device is moved about every ten minutes.
final class DeviceMoves: Scene {
    override func begin(_ flight: Flight) { next = 200 + random.range(0, 400) }

    override func fly(_ flight: Flight) {
        guard flight.time >= next else { return }
        flight.nextMove = flight.time
        next = flight.time + random.range(480, 720)
    }
}

/// For 6 to 15 minutes another app is in front, again and again, and this one sleeps.
final class OtherApp: Scene {
    private var until = -1.0

    override func begin(_ flight: Flight) { next = 420 + random.range(0, 600) }

    override func isAppGone(at time: Double) -> Bool {
        if time >= next { until = time + 600 * random.range(0.6, 1.5); next = until + random.range(600, 1_300) }
        return time <= until
    }

    /// When the app was started late in the flight, the other one does not come at once.
    override func fly(_ flight: Flight) {
        if flight.time > until + 5 && next < flight.time - 700 { next = flight.time + random.range(600, 1_300) }
    }

    /// GPS needs some seconds after that.
    override func gps(_ air: FlightConditions, at time: Double) -> FlightConditions { until > 0 && time < until + 12 ? FlightConditions() : air }
}

/// The app is started in flight.
final class LateStart: Scene {
    override func begin(_ flight: Flight) { next = random.range(400, max(500, flight.legs.reduce(0) { $0 + $1.seconds } * 0.6)) }
    override func isAppGone(at time: Double) -> Bool { time < next }
}
