import Foundation
import Accelerate

/// Fixed analysis constants for the engine-sound listener. Ported from
/// `python-legacy/powerplant/detector.py`; change both together (the fixtures in
/// `PowerplantDSPTests` are generated from the Python and will fail if they drift).
enum PowerplantDSP {
    /// Analysis rate. Everything useful (half-orders up to 16E at redline) sits below 1 kHz.
    static let sampleRate: Double = 4_000
    /// 2 s window: resolves the 0.5E line spacing at idle (about 6 Hz) with room to spare.
    static let windowLength = 8_000
    /// 0.5 s hop.
    static let hopLength = 2_000
    static let fftLength = 16_384
    static let log2FFT: vDSP_Length = 14
    static let halfFFT = 8_192
    static let specCount = 8_193
    static let binHz = sampleRate / Double(fftLength)
    /// Phone microphones are too rolled off below this to trust.
    static let fMin = 25.0
    static let fMax = 1_000.0
    /// Highest crank order the template and features use.
    static let maxOrder = 16.0
    /// RPM search grid step in crank Hz (3 RPM).
    static let gridHz = 0.05
    /// +/- tolerance around each line, in crank orders.
    static let lineTolOrder = 0.1
    static let eps: Float = 1e-12
}

/// Hann-windowed, zero-padded power spectrum of one 2 s window, plus its log10.
///
/// CODING STANDARD: NASA/JPL "Power of Ten", as in `MFCC.swift`. Fixed loop bounds, no heap
/// allocation after `init` (every buffer below is preallocated and written in place), inputs
/// validated with a safe return, at least two assertions per substantive function, and pointer use
/// limited to single-level `withUnsafe…BufferPointer` scopes. Not reentrant: one instance per
/// analysis queue.
final class EngineSpectrum {
    private let window: [Float]
    private let fftSetup: FFTSetup
    private var buffer = [Float](repeating: 0, count: PowerplantDSP.fftLength)
    private var realp = [Float](repeating: 0, count: PowerplantDSP.halfFFT)
    private var imagp = [Float](repeating: 0, count: PowerplantDSP.halfFFT)
    /// |X|^2 / N, matching numpy `rfft` scaling.
    private(set) var power = [Float](repeating: 0, count: PowerplantDSP.specCount)
    /// log10(power + eps).
    private(set) var logPower = [Float](repeating: 0, count: PowerplantDSP.specCount)

    init() {
        window = EngineSpectrum.makeSymmetricHann(PowerplantDSP.windowLength)
        guard let setup = vDSP_create_fftsetup(PowerplantDSP.log2FFT, FFTRadix(kFFTRadix2)) else {
            fatalError("EngineSpectrum: vDSP FFT setup allocation failed at init")
        }
        fftSetup = setup
        assert(window.count == PowerplantDSP.windowLength)
        assert(PowerplantDSP.fftLength == 1 << Int(PowerplantDSP.log2FFT))
    }

    deinit { vDSP_destroy_fftsetup(fftSetup) }

    /// numpy `np.hanning`: symmetric, N-1 denominator (vDSP's Hann is the periodic one).
    private static func makeSymmetricHann(_ n: Int) -> [Float] {
        precondition(n > 1)
        var w = [Float](repeating: 0, count: n)  // p10: alloc-ok once, for init
        for i in 0..<n { w[i] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))) }
        return w
    }

    /// Analyse exactly `windowLength` samples. Returns false (spectrum untouched) on bad input.
    func analyze(_ x: UnsafeBufferPointer<Float>) -> Bool {
        guard x.count == PowerplantDSP.windowLength, let base = x.baseAddress else { return false }
        assert(buffer.count == PowerplantDSP.fftLength)
        var mean: Float = 0
        vDSP_meanv(base, 1, &mean, vDSP_Length(x.count))
        guard mean.isFinite else { return false }
        for i in 0..<PowerplantDSP.windowLength { buffer[i] = (x[i] - mean) * window[i] }
        for i in PowerplantDSP.windowLength..<PowerplantDSP.fftLength { buffer[i] = 0 }
        for k in 0..<PowerplantDSP.halfFFT { realp[k] = buffer[2 * k]; imagp[k] = buffer[2 * k + 1] }
        runFFT()
        fillPower()
        fillLogPower()
        assert(power[0] >= 0)
        return logPower[PowerplantDSP.halfFFT].isFinite
    }

    private func runFFT() {
        assert(realp.count == PowerplantDSP.halfFFT && imagp.count == PowerplantDSP.halfFFT)
        realp.withUnsafeMutableBufferPointer { rp in
            imagp.withUnsafeMutableBufferPointer { ip in
                guard let rb = rp.baseAddress, let ib = ip.baseAddress else { return }
                var split = DSPSplitComplex(realp: rb, imagp: ib)
                vDSP_fft_zrip(fftSetup, &split, 1, PowerplantDSP.log2FFT, FFTDirection(FFT_FORWARD))
            }
        }
    }

    /// vDSP's packed real FFT is 2x the DFT, with DC in realp[0] and Nyquist in imagp[0].
    private func fillPower() {
        let half = PowerplantDSP.halfFFT
        let invN = 1 / Float(PowerplantDSP.fftLength)
        assert(power.count == half + 1)
        power[0] = (realp[0] * 0.5) * (realp[0] * 0.5) * invN
        power[half] = (imagp[0] * 0.5) * (imagp[0] * 0.5) * invN
        for k in 1..<half {
            let re = realp[k] * 0.5
            let im = imagp[k] * 0.5
            power[k] = (re * re + im * im) * invN
        }
        assert(power[half] >= 0)
    }

    private func fillLogPower() {
        assert(logPower.count == power.count)
        var eps = PowerplantDSP.eps
        var n = Int32(PowerplantDSP.specCount)
        power.withUnsafeBufferPointer { src in
            logPower.withUnsafeMutableBufferPointer { dst in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                vDSP_vsadd(s, 1, &eps, d, 1, vDSP_Length(PowerplantDSP.specCount))
                vvlog10f(d, d, &n)
            }
        }
        assert(n == Int32(PowerplantDSP.specCount))
    }
}
