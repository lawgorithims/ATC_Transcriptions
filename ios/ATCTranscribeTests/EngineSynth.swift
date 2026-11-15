import Foundation

/// Test-only port of `python-legacy/powerplant/synth.py`: a deterministic synthetic piston engine
/// heard from the cabin. It must stay bit-for-bit in step with the Python (same LCG, same draw
/// order, same kernel), because `PowerplantDSPTests` compares the Swift detector against numbers the
/// Python detector printed for these exact signals (`ios/Tools/gen_powerplant_fixtures.py`).
enum EngineSynth {
    static let sampleRate = 4_000.0
    static let kernelLength = 200
    static let propHarmonics = 6

    struct LCG {
        var state: UInt32
        /// Uniform in [-1, 1).
        mutating func uniform() -> Double {
            state = state &* 1_664_525 &+ 1_013_904_223
            return Double(state) / 4_294_967_296.0 * 2 - 1
        }
    }

    struct Spec {
        var rpm0 = 2_400.0
        var slope = 0.0
        var cylinders = 4
        var blades = 2
        var gearRatio = 1.0
        var strength: [Double] = [1.0, 0.97, 1.02, 0.99]
        var cov = 0.03
        var misfireProb = 0.0
        var propAmp = 0.6
        var noiseRMS = 0.05
        var seconds = 2.0
        var seed: UInt32 = 12_345
    }

    static func kernel() -> [Double] {
        (0..<kernelLength).map { i in
            let t = Double(i) / sampleRate
            return exp(-t / 0.004) * sin(2 * .pi * 350 * t) + 0.5 * exp(-t / 0.012) * sin(2 * .pi * 60 * t)
        }
    }

    static func revs(_ s: Spec, _ n: Int) -> Double {
        let t = Double(n) / sampleRate
        return (s.rpm0 * t + 0.5 * s.slope * t * t) / 60
    }

    static func impulses(_ s: Spec, count: Int, rng: inout LCG) -> [Double] {
        precondition(s.strength.count == s.cylinders)
        var imp = [Double](repeating: 0, count: count)
        var next = 0
        for n in 0..<count {
            let reached = Int((revs(s, n) * Double(s.cylinders) / 2).rounded(.down))
            if reached < next { continue }
            var amp = s.strength[next % s.cylinders] * (1 + s.cov * rng.uniform())
            if rng.uniform() * 0.5 + 0.5 < s.misfireProb { amp = 0 }
            imp[n] = amp
            next = reached + 1
        }
        return imp
    }

    static func synthesize(_ s: Spec) -> [Float] {
        let count = Int((s.seconds * sampleRate).rounded())
        var rng = LCG(state: s.seed)
        let imp = impulses(s, count: count, rng: &rng)
        let k = kernel()
        var y = [Double](repeating: 0, count: count)
        for n in 0..<count where imp[n] != 0 {
            for l in 0..<kernelLength where n + l < count { y[n + l] += imp[n] * k[l] }
        }
        for n in 0..<count {
            let r = revs(s, n)
            for h in 1...propHarmonics {
                y[n] += s.propAmp / Double(h) * sin(2 * .pi * Double(h * s.blades) * s.gearRatio * r)
            }
        }
        for n in 0..<count { y[n] += rng.uniform() * s.noiseRMS * 3.0.squareRoot() }
        return y.map { Float($0) }
    }
}
