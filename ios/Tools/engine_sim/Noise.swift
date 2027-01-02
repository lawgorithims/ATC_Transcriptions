import Accelerate
import Foundation

/// Noise in loops of two minutes without a seam, and speech. Each is made once for the process.
enum Noise {
    private static let countLog2 = 19
    static let count = 1 << countLog2

    /// The air along the skin: it falls by about 6 dB an octave above 100 Hz.
    static let skin = loop(seed: 11) { hz in 1 / (1 + pow(hz / 100, 2)).squareRoot() * (hz > 15 ? 1 : 0.2) * 2.squareRoot() }
    /// An open window: a low rumble.
    static let rumble = loop(seed: 12) { hz in 1 / (1 + pow(hz / 45, 4)).squareRoot() * 1.41 }
    /// Rain, vents, hiss: the same at every frequency.
    static let hiss = loop(seed: 13) { hz in hz < 1_900 ? 1 : 0 }
    /// 24 pieces of speech.
    static let voices = (0..<24).map { voice(seed: UInt64(900 + $0)) }

    /// Where the filter is 1, each hertz has noise of RMS 1.
    private static func loop(seed: UInt64, _ filter: (Double) -> Double) -> [Float] {
        var random = SimRandom(seed), re = [Double](repeating: 0, count: count / 2), im = re, wanted = 0.0, sum = 0.0
        for b in 1..<count / 2 {
            let g = filter(Double(b) * PowerplantDSP.sampleRate / Double(count))
            re[b] = g * random.gauss()
            im[b] = g * random.gauss()
            wanted += g * g
        }
        let setup = vDSP_create_fftsetupD(vDSP_Length(countLog2), FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetupD(setup) }
        re.withUnsafeMutableBufferPointer { a in
            im.withUnsafeMutableBufferPointer { b in
                var bins = DSPDoubleSplitComplex(realp: a.baseAddress!, imagp: b.baseAddress!)
                vDSP_fft_zripD(setup, &bins, 1, vDSP_Length(countLog2), FFTDirection(FFT_INVERSE))
            }
        }
        for i in re.indices { sum += re[i] * re[i] + im[i] * im[i] }
        let scale = (wanted * PowerplantDSP.sampleRate / Double(count) / (sum / Double(count))).squareRoot()
        return (0..<count).map { Float(($0 & 1 == 0 ? re[$0 >> 1] : im[$0 >> 1]) * scale) }
    }

    /// Something like speech, 1 to 6 seconds of it: a buzz with a melody, in syllables, through two resonances that move, with a little hiss.
    private static func voice(seed: UInt64) -> [Float] {
        let rate = PowerplantDSP.sampleRate
        var random = SimRandom(seed), out = [Double](repeating: 0, count: Int(random.range(1.2, 6) * rate))
        let pitch = random.chance(0.7) ? random.range(95, 150) : random.range(170, 240)
        var melody = Wander(), phase = 0.0, buzz = 0.0, loudness = 0.0, goal = 0.0, nextSyllable = 0.0
        var resonance = [500.0, 1_400.0], wanted = resonance, last = [0.0, 0.0], before = [0.0, 0.0]
        for k in out.indices {
            let t = Double(k) / rate
            if t >= nextSyllable {
                nextSyllable = t + random.range(0.08, 0.28)
                goal = random.chance(0.2) ? 0.05 : random.range(0.5, 1.2)
                wanted = [random.range(280, 780), random.range(900, 1_850)]
            }
            loudness += (goal - loudness) * 0.004
            for j in 0..<2 { resonance[j] += (wanted[j] - resonance[j]) * 0.003 }
            if k % 40 == 0 { melody.step(0.01, memory: 0.5, &random) }
            phase += pitch * (1 + 0.12 * melody.value) / rate
            var x = 0.05 * random.gauss()
            if phase >= 1 { phase -= 1; x += 6 }
            buzz = 0.82 * buzz + x
            var sum = 0.4 * buzz
            for j in 0..<2 {
                let r = exp(-.pi * (j == 0 ? 70.0 : 110.0) / rate), c = 2 * r * cos(2 * .pi * resonance[j] / rate)
                let y = (1 - r) * x + c * last[j] - r * r * before[j]
                before[j] = last[j]
                last[j] = y
                sum += (j == 0 ? 9 : 5) * y
            }
            out[k] = loudness * sum
        }
        return normal(out)
    }

    /// Mean 0, RMS 1.
    static func normal(_ x: [Double]) -> [Float] {
        let mean = x.reduce(0, +) / Double(x.count), rms = (x.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(x.count)).squareRoot()
        return x.map { Float(($0 - mean) / rms) }
    }
}
