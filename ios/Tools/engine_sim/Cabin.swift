import Accelerate
import Foundation

/// A spectrum up to 2 kHz, at a fixed place in memory as vDSP wants it.
final class Spectrum {
    /// vDSP rounds the last digit by where a number lies in memory. These lie as in a Swift array, 32 bytes behind the start of their block, as they
    /// did in the first checks of the watch. So a flight of those checks is still the same one, to the last digit.
    private static let offset = 8
    var bins: DSPSplitComplex

    init() {
        func zeros() -> UnsafeMutablePointer<Float> {
            let block = UnsafeMutablePointer<Float>.allocate(capacity: Spectrum.offset + Cabin.bins)
            block.initialize(repeating: 0, count: Spectrum.offset + Cabin.bins)
            return block + Spectrum.offset
        }
        bins = DSPSplitComplex(realp: zeros(), imagp: zeros())
    }

    deinit {
        (bins.realp - Spectrum.offset).deallocate()
        (bins.imagp - Spectrum.offset).deallocate()
    }

    /// Of a pulse of this shape, which is taken at eight times the sample rate so that nothing above 2 kHz folds back.
    convenience init(seconds: Double, _ shape: (Double) -> Double) {
        self.init()
        let rate = Cabin.rate * 8, x = (0..<Int(seconds * rate)).map { shape(Double($0) / rate) }
        for b in 0..<Cabin.bins {
            let w = 2 * Double.pi * Double(b) * Cabin.rate / Double(Cabin.length) / rate
            var c = 0.0, s = 0.0
            for i in x.indices { c += x[i] * cos(w * Double(i)); s -= x[i] * sin(w * Double(i)) }
            bins.realp[b] = Float(c / 8)
            bins.imagp[b] = Float(s / 8)
        }
    }

    /// The same pulse, later and louder.
    func changed(after seconds: Double, times factor: Double) -> Spectrum {
        let out = Spectrum()
        for b in 0..<Cabin.bins {
            let w = 2 * Double.pi * Double(b) * Cabin.rate / Double(Cabin.length) * seconds, c = Float(cos(w)), d = Float(-sin(w))
            let re = bins.realp[b] * Float(factor), im = bins.imagp[b] * Float(factor)
            out.bins.realp[b] = re * c - im * d
            out.bins.imagp[b] = re * d + im * c
        }
        return out
    }

    func level(at hertz: Double) -> Double {
        let b = min(max(Int((hertz * Double(Cabin.length) / Cabin.rate).rounded()), 1), Cabin.bins - 1)
        return Double(bins.realp[b] * bins.realp[b] + bins.imagp[b] * bins.imagp[b]).squareRoot()
    }
}

/// The way from the engine and the prop to the device. The cabin rings at many frequencies, its modes. Every source excites each of them
/// differently, and the device hears each of them according to its place; a part of the sound comes straight. So a device that is moved
/// hears every tone of every source in another way.
final class Cabin {
    static let rate = PowerplantDSP.sampleRate
    /// Samples of a transform, 1.02 s: a bin is 0.98 Hz wide.
    static let length = 4_096, bins = length / 2
    private static let lengthLog2 = vDSP_Length(12)
    /// Samples of a pulse at the device, 0.55 s: a mode at 60 Hz with sharpness 40 has died away to 1/13 by then.
    static let pulseLength = 2_200
    /// A pulse begins at one of so many places between two samples, and so many samples late, because its low-pass rings on both sides.
    static let phases = 8, lead = 12

    private let hertz: [Double], sharpness: [Double]
    /// How each mode answers a source.
    private let answers: [Spectrum]
    /// How the device hears each mode where it is now.
    var place: [Double]
    /// Each mode's way to the device wanders by itself, over 2 minutes and over 4 s, by this share. In a stripped Cessna the firing tone in the
    /// cabin moved by 12 to 20 dB within three minutes, while the exhaust stood still within 1 dB (NASA CR-172152). Long averages moved by 1 to 3 dB.
    private var drift: [Wander], sway: [Wander]
    private let driftShare: Double, swayShare: Double
    /// Rough air shakes the engine mounts: 1 = as usual.
    var shake = 1.0
    private let band: [Float]
    private let setup = vDSP_create_fftsetup(Cabin.lengthLog2, FFTRadix(kFFTRadix2))!
    private let way = Spectrum(), sound = Spectrum(), work = Spectrum()

    /// `volume` 1: a cabin for four. The modes of a Cessna 172 were 2 to 3 Hz wide at 32 to 64 Hz, which is where sharpness 10 to 40 comes from.
    init(volume: Double, _ random: inout SimRandom) {
        var hertz: [Double] = [], sharpness: [Double] = [], at = 48.0 / pow(volume, 1 / 3)
        while at < 1_000 {
            at += max(7, 34 * pow(80 / at, 1.6)) / volume.squareRoot() * random.range(0.35, 1.65)
            hertz.append(at)
            sharpness.append(random.range(10, 40) * pow(at / 100, 0.25))
        }
        self.hertz = hertz
        self.sharpness = sharpness
        place = hertz.map { _ in random.gauss() }
        drift = hertz.map { _ in Wander(value: random.gauss()) }
        sway = hertz.map { _ in Wander(value: random.gauss()) }
        let a = random.uniform(), b = random.uniform()
        driftShare = 0.08 + 0.24 * a * a
        swayShare = 0.05 + 0.30 * b * b
        answers = zip(hertz, sharpness).map(Cabin.answer)
        band = (0..<Cabin.bins).map(Cabin.passed)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    private static func answer(_ mode: Double, _ sharpness: Double) -> Spectrum {
        let out = Spectrum()
        for b in 1..<bins {
            let hz = Double(b) * rate / Double(length), a = hz / (mode * sharpness), d = 1 - (hz / mode) * (hz / mode)
            let m = d * d + a * a       // (j a) / (d + j a)
            out.bins.realp[b] = Float(a * a / m)
            out.bins.imagp[b] = Float(a * d / m)
        }
        return out
    }

    /// Nothing at 0 Hz, and nothing above 1,900.
    private static func passed(_ bin: Int) -> Float {
        let hz = Double(bin) * rate / Double(length)
        let high = hz < 1_500 ? 1 : (hz > 1_900 ? 0 : 0.5 + 0.5 * cos(.pi * (hz - 1_500) / 400))
        return Float(high * (hz * hz / (hz * hz + 18 * 18)))
    }

    /// How a source excites each mode.
    func coupling(_ random: inout SimRandom) -> [Double] { hertz.map { _ in random.gauss() } }

    /// Somebody moves the device. `same` 1: it stays where it was, 0: somewhere else.
    func move(same: Double, _ random: inout SimRandom) {
        let other = (1 - same * same).squareRoot()
        for k in place.indices { place[k] = same * place[k] + other * random.gauss() }
    }

    /// People move, the air warms.
    func breathe(_ seconds: Double, _ random: inout SimRandom) {
        for k in drift.indices {
            drift[k].step(seconds, memory: 120, &random)
            sway[k].step(seconds, memory: 4, &random)
        }
    }

    /// e^(-j w t) for the lead and each place between two samples.
    private static let delays: [Spectrum] = (0..<phases).map { p in
        let out = Spectrum(), shift = 2 * Double.pi * (Double(lead) - Double(p) / Double(phases)) / Double(length)
        for b in 0..<bins {
            out.bins.realp[b] = Float(cos(shift * Double(b)))
            out.bins.imagp[b] = Float(-sin(shift * Double(b)))
        }
        return out
    }

    /// The sound of one pulse at the device, one `pulseLength` for each place between two samples.
    func pulse(_ source: Spectrum, direct: Double, coupling: [Double]) -> [Float] {
        let n = vDSP_Length(Cabin.bins)
        var direct = Float(direct)
        vDSP_vfill(&direct, way.bins.realp, 1, n)
        vDSP_vclr(way.bins.imagp, 1, n)
        for k in hertz.indices {
            var g = Float(coupling[k] * place[k] * (1 + driftShare * drift[k].value + swayShare * shake * sway[k].value))
            vDSP_vsma(answers[k].bins.realp, 1, &g, way.bins.realp, 1, way.bins.realp, 1, n)
            vDSP_vsma(answers[k].bins.imagp, 1, &g, way.bins.imagp, 1, way.bins.imagp, 1, n)
        }
        vDSP_zvmul(&way.bins, 1, &source.bins, 1, &sound.bins, 1, n, 1)
        vDSP_vmul(sound.bins.realp, 1, band, 1, sound.bins.realp, 1, n)
        vDSP_vmul(sound.bins.imagp, 1, band, 1, sound.bins.imagp, 1, n)
        var out = [Float](repeating: 0, count: Cabin.pulseLength * Cabin.phases)
        for p in 0..<Cabin.phases {
            vDSP_zvmul(&sound.bins, 1, &Cabin.delays[p].bins, 1, &work.bins, 1, n, 1)
            work.bins.realp[0] = 0
            work.bins.imagp[0] = 0
            vDSP_fft_zrip(setup, &work.bins, 1, Cabin.lengthLog2, FFTDirection(FFT_INVERSE))
            for i in 0..<Cabin.pulseLength / 2 {
                out[p * Cabin.pulseLength + 2 * i] = work.bins.realp[i] / Float(Cabin.length)
                out[p * Cabin.pulseLength + 2 * i + 1] = work.bins.imagp[i] / Float(Cabin.length)
            }
        }
        return out
    }
}
