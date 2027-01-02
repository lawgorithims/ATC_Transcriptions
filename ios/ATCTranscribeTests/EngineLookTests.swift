import XCTest
@testable import ATCTranscribe

/// One look at the engine in flight: the RPM it finds (`RPMFinder`), and what `EngineLookMaker` makes of 8 seconds of sound.
final class EngineLookTests: XCTestCase {
    // MARK: RPM

    private static let lowest = 22.5, count = 480          // 1,350 to 2,787 RPM
    private var random = SimRandom(11)

    /// One look: each peak is an RPM and how well it fits. Every window has its own noise.
    private func look(_ f: inout RPMFinder, _ peaks: [(rpm: Double, fit: Double)], noise: Double = 0.15) -> Double {
        f.begin()
        for _ in 0..<RPMFinder.windows {
            var fits = (0..<Self.count).map { _ in noise * random.gauss() }
            for p in peaks {
                let middle = Int(((p.rpm / 60 - Self.lowest) / PowerplantDSP.gridHz).rounded())
                for i in -4...4 where fits.indices.contains(middle + i) { fits[middle + i] += p.fit * (1 - abs(Double(i)) / 5) }
            }
            XCTAssertTrue(f.add(fits, count: Self.count, lowest: Self.lowest))
        }
        return f.decide()
    }

    func testRPMIsFoundThroughTheNoise() {
        for rpm in [1_400.0, 1_950, 2_400, 2_750] {
            var f = RPMFinder(capacity: Self.count)
            for _ in 0..<5 { XCTAssertEqual(look(&f, [(rpm, 0.8), (rpm * 2 / 3, 0.4)]), rpm, accuracy: 0.004 * rpm) }
        }
    }

    /// With a stopped cylinder another RPM can fit better in one look. That is not enough to believe it.
    func testOneOddLookDoesNotMoveRPM() {
        var f = RPMFinder(capacity: Self.count)
        for i in 0..<30 {
            let isOdd = i % 5 == 4
            XCTAssertEqual(look(&f, [(2_400, 0.7), (1_600, isOdd ? 1.05 : 0.5)]), 2_400, accuracy: 10, "look \(i)")
        }
    }

    /// The first looks after takeoff can be wrong, also when they agree. RPM must not stay there.
    func testAWrongStartIsGivenUp() {
        var f = RPMFinder(capacity: Self.count)
        for _ in 0..<8 { XCTAssertEqual(look(&f, [(2_400, 0.5), (1_600, 0.9)]), 1_600, accuracy: 10) }
        var looks = 0
        while abs(look(&f, [(2_400, 0.9), (1_600, 0.5)]) - 2_400) > 10 && looks < 10 { looks += 1 }
        XCTAssertLessThanOrEqual(looks, 2)
    }

    func testRPMFollowsTheThrottle() {
        var f = RPMFinder(capacity: Self.count)
        for rpm in [2_600.0, 2_600, 2_350, 2_345, 2_355, 1_500, 1_500, 2_500] { XCTAssertEqual(look(&f, [(rpm, 1)]), rpm, accuracy: 10) }
    }

    /// A cylinder that stops takes RPM down with it, and several RPMs fit about as well. The one nearby is right.
    func testANearbyRPMIsLikelier() {
        var f = RPMFinder(capacity: Self.count)
        for _ in 0..<5 { _ = look(&f, [(2_400, 1)]) }
        for _ in 0..<3 { XCTAssertEqual(look(&f, [(2_200, 0.7), (1_467, 0.8)]), 2_200, accuracy: 10) }
    }

    func testNoiseHasNoRPM() {
        var f = RPMFinder(capacity: Self.count)
        for _ in 0..<5 { XCTAssertTrue(look(&f, [], noise: 0.04).isNaN) }
        XCTAssertTrue(RPMFinder(capacity: 10).isEmptyLookUnheard)
    }

    /// One window that cannot be judged is not the end of an RPM, and other rates than before are refused.
    func testWhatDoesNotFitTogetherIsLeftOut() {
        var f = RPMFinder(capacity: Self.count)
        f.begin()
        var fits = [Double](repeating: -.infinity, count: Self.count)
        XCTAssertTrue(f.add(fits, count: Self.count, lowest: Self.lowest))
        for i in fits.indices { fits[i] = i == 250 ? 2 : 0 }
        for _ in 0..<3 { XCTAssertTrue(f.add(fits, count: Self.count, lowest: Self.lowest)) }
        XCTAssertFalse(f.add(fits, count: Self.count, lowest: Self.lowest), "four windows are a look")
        XCTAssertEqual(f.decide(), (Self.lowest + 250 * PowerplantDSP.gridHz) * 60, accuracy: 0.01)
        f.begin()
        XCTAssertFalse(f.add(fits, count: Self.count - 1, lowest: Self.lowest))
        XCTAssertFalse(f.add(fits, count: Self.count, lowest: 30))
        XCTAssertTrue(f.decide().isNaN)
    }

    // MARK: looks at an engine

    /// 8 seconds of an engine that already runs steadily.
    private func sound(_ e: SimEngine) -> [Float] {
        var all = [Float](), part = [Float](repeating: 0, count: SimEngine.stepSamples)
        for _ in 0..<5 { e.render(into: &part) }
        while all.count < CrankComb.length { e.render(into: &part); all += part }
        return Array(all.prefix(CrankComb.length))
    }

    private func engine(_ kind: SimEngine.Kind, share: Double = 0.9, dead: Int? = nil, seed: UInt64 = 3) -> SimEngine {
        let e = SimEngine(kind, seed: seed, rpm: share * Double(kind.spec.rpmMax))
        e.power = 0.7
        e.wind = 0.6
        e.deadCylinder = dead
        return e
    }

    /// Every kind of engine in the tests: RPM is right, before and after a cylinder stops, and the sound between the beats says that it did.
    func testAStoppedCylinderIsHeardOnEveryEngine() throws {
        for kind in SimEngine.fleet {
            let maker = try XCTUnwrap(EngineLookMaker(spec: kind.spec)), rpm = 0.9 * Double(kind.spec.rpmMax)
            func look(_ dead: Int?) -> EngineLook { sound(engine(kind, dead: dead)).withUnsafeBufferPointer { maker.look($0, time: 0) } }
            let healthy = look(nil), rough = look(1)
            XCTAssertEqual(healthy.rpm, rpm, accuracy: 0.01 * rpm, kind.name)
            XCTAssertEqual(rough.rpm, rpm, accuracy: 0.01 * rpm, "\(kind.name), one stopped")
            XCTAssertTrue(healthy.isSteady && rough.isSteady, kind.name)
            XCTAssertGreaterThan(rough.betweenDB, healthy.betweenDB + 6, "\(kind.name): the sound between the beats")
            // Some of its tones ring in the cabin and others do not, so it is not 1 exactly.
            XCTAssertTrue((0.5...2).contains(pow(10, rough.between / 20)), "\(kind.name): about as loud as one cylinder")
        }
    }

    /// A fixed-pitch prop speeds up in a descent.
    func testRPMJustOverTheRedlineIsFound() throws {
        let maker = try XCTUnwrap(EngineLookMaker(spec: SimEngine.o360.spec))
        let look = sound(engine(SimEngine.o360, share: 1.025)).withUnsafeBufferPointer { maker.look($0, time: 0) }
        XCTAssertEqual(look.rpm, 1.025 * 2_700, accuracy: 20)
    }

    /// A cylinder that stops for 3 seconds takes a tenth of RPM with it, when nothing holds RPM.
    func testRPMThatDropsWithinALookIsFollowed() throws {
        for kind in [SimEngine.o360, SimEngine.fleet[1]] {
            var spec = kind.spec
            for propeller in PowerplantSpec.Propeller.allCases {
                spec.propeller = propeller
                let maker = try XCTUnwrap(EngineLookMaker(spec: spec)), e = engine(kind), rpm = e.rpm
                e.settling = 0.5
                var all = [Float](), part = [Float](repeating: 0, count: SimEngine.stepSamples)
                for _ in 0..<5 { e.render(into: &part) }
                while all.count < CrankComb.length {
                    e.rpmTarget = (8_000..<20_000).contains(all.count) ? 0.89 * rpm : rpm
                    e.render(into: &part)
                    all += part
                }
                let look = all.prefix(CrankComb.length).withUnsafeBufferPointer { maker.look($0, time: 0) }
                XCTAssertFalse(look.isHeard && look.isSteady, kind.name)
                XCTAssertGreaterThan(look.swing, 0.06, kind.name)
                XCTAssertEqual(look.top, rpm, accuracy: 0.01 * rpm, kind.name)
                XCTAssertEqual(look.low, 0.9 * rpm, accuracy: 0.03 * rpm, kind.name)
            }
        }
        let calm = try XCTUnwrap(EngineLookMaker(spec: SimEngine.o360.spec))
        XCTAssertEqual(sound(engine(SimEngine.o360)).withUnsafeBufferPointer { calm.look($0, time: 0) }.swing, 0)
    }

    /// When the cabin is so loud that hardly anything of the engine is left, each part of the sound seems to have another RPM. That is no swing.
    func testAShakyRPMIsNoSwing() throws {
        var shaky = 0, swings: [Double] = []
        for kind in [SimEngine.o360, SimEngine.fleet[1], SimEngine.fleet[2]] {
            let maker = try XCTUnwrap(EngineLookMaker(spec: kind.spec))
            for (n, loudness) in [18.0, 20, 22, 24].enumerated() {
                for seed in UInt64(1)...6 {
                    let clean = sound(engine(kind, seed: seed))
                    let level = (clean.reduce(0) { $0 + Double($1 * $1) } / Double(clean.count)).squareRoot() * pow(10, loudness / 20)
                    var r = SimRandom(seed &+ UInt64(100 * n))
                    let look = clean.map { $0 + Float(level * r.gauss()) }.withUnsafeBufferPointer { maker.look($0, time: 0) }
                    if !(look.isHeard && look.isSteady) { shaky += 1 }
                    swings.append(look.swing)
                }
            }
        }
        XCTAssertGreaterThan(shaky, 20, "not loud enough for this test")
        XCTAssertLessThan(swings.max() ?? 1, RPMDips.governedSwing)
    }

    /// The pilot pulls the throttle back 2 seconds before the end. Most of the sound still has one RPM, but it is no steady look.
    func testAThrottleStepIsNoSteadyLook() throws {
        for kind in SimEngine.fleet {
            for share in [0.85, 0.8, 0.7] {
                let maker = try XCTUnwrap(EngineLookMaker(spec: kind.spec)), e = engine(kind), rpm = e.rpm
                e.settling = 0.3
                var all = [Float](), part = [Float](repeating: 0, count: SimEngine.stepSamples)
                for _ in 0..<5 { e.render(into: &part) }
                while all.count < CrankComb.length {
                    e.rpmTarget = all.count < 24_000 ? rpm : share * rpm
                    e.render(into: &part)
                    all += part
                }
                let look = all.prefix(CrankComb.length).withUnsafeBufferPointer { maker.look($0, time: 0) }
                XCTAssertFalse(look.isHeard && look.isSteady, "\(kind.name), to \(share)")
            }
        }
    }

    /// 8 seconds of the firing tones of a four at 2,400 RPM in some wind. Each has its own strength, and turns with the crank or with
    /// `wobbling`, a crank whose RPM jumps every quarter second, by about so much.
    private func tones(_ parts: [(order: Double, size: Double, isWobbling: Bool)], by rpm: Double = 24, seed: UInt64) -> [Float] {
        var r = SimRandom(seed), steady = 0.0, wobbling = 0.0, jump = 0.0
        return (0..<CrankComb.length).map { n in
            if n % 1_000 == 0 { jump = rpm * r.gauss() }
            steady += 2_400 / 60 / PowerplantDSP.sampleRate
            wobbling += (2_400 + jump) / 60 / PowerplantDSP.sampleRate
            let sum = parts.reduce(0) { $0 + $1.size * sin(2 * .pi * $1.order * ($1.isWobbling ? wobbling : steady) + $1.order) }
            return Float(sum + 0.02 * r.gauss())
        }
    }

    /// When the crank jumps, all its tones jump. A single one that does, such as the propeller's in a gust, is no uneven engine.
    func testOnlyWhatTheTonesAgreeOnIsUneven() throws {
        let maker = try XCTUnwrap(EngineLookMaker(spec: SimEngine.o360.spec))
        func jumps(_ parts: [(Double, Double, Bool)], by rpm: Double = 24, _ seed: UInt64) -> Double {
            let look = tones(parts.map { (order: $0.0, size: $0.1, isWobbling: $0.2) }, by: rpm, seed: seed).withUnsafeBufferPointer { maker.look($0, time: 0) }
            XCTAssertEqual(look.rpm, 2_400, accuracy: 24)
            return look.unevenness
        }
        for seed in UInt64(1)...6 {
            let calm = jumps([(2, 0.1, false), (4, 0.1, false), (6, 0.3, false), (8, 0.1, false)], seed)
            let engine = jumps([(2, 0.1, true), (4, 0.1, true), (6, 0.3, true), (8, 0.1, true)], seed)
            let propeller = jumps([(2, 0.1, false), (4, 0.1, false), (6, 0.3, true), (8, 0.1, false)], seed)
            XCTAssertLessThan(calm, 0.2)
            XCTAssertGreaterThan(engine, 1)
            XCTAssertLessThan(propeller, 0.5 * engine, "the strongest tone alone")
            // A tone that jumps so far is lost, and counts for little anyway. One that jumps less, and is far louder than the others, is not.
            let loud = jumps([(2, 0.02, false), (4, 0.02, false), (6, 0.5, true), (8, 0.02, false)], by: 5, seed)
            let all = jumps([(2, 0.02, true), (4, 0.02, true), (6, 0.5, true), (8, 0.02, true)], by: 5, seed)
            XCTAssertLessThan(loud, 0.75 * all, "the others do not agree")
            XCTAssertTrue(jumps([(6, 0.3, true)], seed).isNaN, "with one tone nobody can tell")
        }
    }

    /// A diesel with a gearbox, in its usual cruise. The tones of its propeller are ten times as loud as the firing tones, and lie 13 and 26 Hz below them.
    /// That moves the phase of both, and at this RPM both in step. The crank turns evenly all the same. And when it does not, that is still heard.
    func testALoudPropellerBesideTheBeatIsNoMiss() throws {
        let spec = PowerplantSpec(cylinders: 4, propBlades: 3, gearRatio: 0.592, rpmMin: 1_600, rpmMax: 3_880), blade = 3 * spec.gearRatio, rpm = 3_535.0
        let maker = try XCTUnwrap(EngineLookMaker(spec: spec))
        func jumps(_ seed: UInt64, isMissing: Bool) -> Double {
            var r = SimRandom(seed), turns = 0.0, jump = 0.0
            let sound = (0..<CrankComb.length).map { n -> Float in
                if n % 1_000 == 0 && isMissing { jump = 0.01 * r.gauss() }
                turns += rpm * (1 + jump) / 60 / PowerplantDSP.sampleRate
                let firing = 0.1 * sin(2 * .pi * 2 * turns) + 0.05 * sin(2 * .pi * 4 * turns)
                let propeller = sin(2 * .pi * blade * turns) + 0.5 * sin(2 * .pi * 2 * blade * turns + Double(seed))
                return Float(firing + propeller + 0.02 * r.gauss())
            }
            let look = sound.withUnsafeBufferPointer { maker.look($0, time: 0) }
            XCTAssertEqual(look.rpm, rpm, accuracy: 0.01 * rpm)
            return look.unevenness
        }
        for seed in UInt64(1)...6 {
            XCTAssertLessThan(jumps(seed, isMissing: false), 0.1, "seed \(seed)")
            XCTAssertGreaterThan(jumps(seed, isMissing: true), 1, "seed \(seed)")
        }
    }

    func testOneToneInEitherMeasurementSaysNothing() {
        XCTAssertEqual(EngineLook.unevenness(0.002, smooth: 0.0004), 0.8, accuracy: 1e-9)
        XCTAssertEqual(EngineLook.unevenness(0.002, smooth: 0.004), 2, accuracy: 1e-9)
        XCTAssertTrue(EngineLook.unevenness(0.002, smooth: .nan).isNaN)
        XCTAssertTrue(EngineLook.unevenness(.nan, smooth: 0.002).isNaN)
    }

    func testWindAloneIsNoEngine() throws {
        let maker = try XCTUnwrap(EngineLookMaker(spec: SimEngine.o360.spec))
        var r = SimRandom(8)
        for _ in 0..<5 {
            let wind = (0..<CrankComb.length).map { _ in Float(0.05 * r.gauss()) }
            XCTAssertFalse(wind.withUnsafeBufferPointer { maker.look($0, time: 0) }.isHeard)
        }
    }

    /// A voice has tones as well, but no RPM that stays. When nothing else is heard, the card has to say so. One look in some finds an RPM that holds
    /// for 8 seconds, and hardly ever two looks the same one.
    func testAVoiceIsNoEngine() throws {
        var looks = 0, followed = 0, heard = 0, voices = 0
        for seed in UInt64(1)...16 {
            let watch = try XCTUnwrap(EngineFlightWatch(spec: SimEngine.o360.spec))
            var voice = SimVoice(seed: seed), now = 0.0
            while watch.looks < 8 {
                now += 0.5
                guard let look = voice.say(2_000).withUnsafeBufferPointer({ watch.hear($0, clipped: false, now: now, groundKt: 110) })?.look else { continue }
                if look.isFollowed { followed += 1 }
            }
            looks += watch.looks
            heard += watch.heardLooks
            if watch.stage == .unheard { voices += 1 }
            XCTAssertEqual((0..<watch.trend.count).filter { watch.trend[$0].rpm.isFinite }.count, watch.heardLooks, "the picture shows no RPM either")
        }
        print("a voice alone: \(looks) looks, \(followed) followed, \(heard) taken for an engine, \(voices) of 16 voices not heard at the end")
        XCTAssertGreaterThan(followed, 6, "not hard enough for this test")
        XCTAssertLessThan(heard, 5)
        XCTAssertGreaterThan(voices, 14)
    }

    // MARK: several looks

    /// So many minutes in level flight, with the RPM of each moment as a share of the one at the start. `each`: after every look.
    private func fly(_ watch: EngineFlightWatch, _ e: SimEngine, _ rpm: Double, from start: Double, minutes: Double, _ share: (Double) -> Double,
                     _ each: (EngineFlightWatch.Heard) -> Void) -> Double {
        var now = start, part = [Float](repeating: 0, count: SimEngine.stepSamples), air = SimCockpit.cruise, toldAt = -Double.infinity
        air.altitudeFt = 4_500
        while now < start + 60 * minutes {
            e.rpmTarget = rpm * share(now - start)
            let isListening = watch.isDue(now)
            if isListening { e.render(into: &part) } else { e.skip() }
            now += SimEngine.step
            if isListening, let heard = part.withUnsafeBufferPointer({ watch.hear($0, clipped: false, now: now, groundKt: 110) }) { each(heard) }
            if now - toldAt >= 5 { watch.follow(air, gravity: nil, now: now); toldAt = now }
        }
        return now
    }

    /// A cylinder that is out for half of every five or six seconds. RPM moves too much for every comparison, but this is an engine, and the pilot is
    /// told what it does, not to put the device somewhere else. A constant-speed prop holds RPM after a second, and then it is too high for another.
    func testAnEngineThatCutsInAndOutIsAnEngine() throws {
        for (propeller, period) in [(PowerplantSpec.Propeller.fixedPitch, 5.0), (.fixedPitch, 6), (.constantSpeed, 5), (.constantSpeed, 6)] {
            var spec = SimEngine.o360.spec
            spec.propeller = propeller
            let watch = try XCTUnwrap(EngineFlightWatch(spec: spec)), e = engine(SimEngine.o360), rpm = e.rpm, isFixed = propeller == .fixedPitch
            e.settling = 0.5
            let now = fly(watch, e, rpm, from: 0, minutes: 8, { _ in 1 }) { XCTAssertTrue($0.isEngine && $0.notice == nil) }
            XCTAssertEqual(watch.stage, .comparing)
            var told: [EngineNotice] = [], stages: [EngineFlightWatch.Stage] = []
            _ = fly(watch, e, rpm, from: now, minutes: 5, {
                let t = $0.truncatingRemainder(dividingBy: period), isOut = t < 2.5
                return isFixed ? (isOut ? 0.88 : 1) : t < 1 ? 0.94 : isOut || t > 3.5 ? 1 : 1.05
            }) {
                if let n = $0.notice { told.append(n) }
                stages.append(watch.stage)
            }
            XCTAssertEqual(told.map(\.kind), [isFixed ? .rpmDips : .rpmSwings], "\(propeller), every \(period) seconds")
            XCTAssertLessThan((told.first?.time ?? .infinity) - now, 120)
            XCTAssertFalse(stages.contains(.unheard), "\(propeller), every \(period) seconds")
            XCTAssertGreaterThan(stages.filter { $0 == .suspicious }.count, stages.count * 2 / 3, "\(propeller), every \(period) seconds: \(stages)")
            XCTAssertGreaterThan(watch.heardLooks, watch.looks * 9 / 10)
        }
    }

    /// RPM that moves all the time: the card says so, and not that it compares.
    func testRPMThatMovesTooMuchIsSaid() throws {
        let watch = try XCTUnwrap(EngineFlightWatch(spec: SimEngine.o360.spec)), e = engine(SimEngine.o360), rpm = e.rpm
        e.settling = 0.5
        var stages: [EngineFlightWatch.Stage] = []
        let now = fly(watch, e, rpm, from: 0, minutes: 8, { Int($0 / 4) % 2 == 0 ? 1 : 0.965 }) { _ in stages.append(watch.stage) }
        XCTAssertEqual(stages.first, .settling)
        XCTAssertEqual(stages.last, .restless, "\(stages)")
        XCTAssertEqual(watch.comparedLooks, 0)
        XCTAssertGreaterThan(watch.heardLooks, watch.looks * 9 / 10, "it is an engine")
        _ = fly(watch, e, rpm, from: now, minutes: 6, { _ in 1 }) { _ in }
        XCTAssertEqual(watch.stage, .comparing, "and that ends with it")
    }
}

private extension RPMFinder {
    /// Decided without a window.
    var isEmptyLookUnheard: Bool { var f = self; f.begin(); return f.decide().isNaN }
}
