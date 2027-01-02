import Foundation

/// Random numbers that are the same on every Mac (SplitMix64). Everything in a flight follows from its number, so it can be flown again.
///
/// Whoever adds a draw in the middle of a flight changes all flights. New things get their own `SimRandom`, as the scenes and the odd sounds do.
struct SimRandom {
    private static let step: UInt64 = 0x9E37_79B9_7F4A_7C15
    private var state: UInt64

    init(_ seed: UInt64) { state = SimRandom.scrambled(seed &+ SimRandom.step) }

    private static func scrambled(_ value: UInt64) -> UInt64 {
        var z = value
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// From 0 up to 1.
    mutating func uniform() -> Double {
        state = state &+ SimRandom.step
        return Double(SimRandom.scrambled(state) >> 11) / 9_007_199_254_740_992
    }

    /// Mean 0, standard deviation 1.
    mutating func gauss() -> Double { (-2 * log(max(uniform(), 1e-300))).squareRoot() * cos(2 * .pi * uniform()) }
    mutating func range(_ low: Double, _ high: Double) -> Double { low + (high - low) * uniform() }
    /// 0 to `count` - 1.
    mutating func below(_ count: Int) -> Int { min(count - 1, Int(uniform() * Double(count))) }
    mutating func pick<T>(_ list: [T]) -> T { list[below(list.count)] }
    mutating func chance(_ share: Double) -> Bool { uniform() < share }
    /// Seconds until the next of something that comes so many times an hour.
    mutating func wait(perHour: Double) -> Double { perHour > 0 ? -log(max(uniform(), 1e-300)) * 3_600 / perHour : .infinity }
    /// Another sequence, for a part that draws by itself.
    mutating func fork() -> SimRandom { SimRandom(UInt64(uniform() * 9e18)) }
}

/// A value that wanders around 0 with standard deviation 1, and forgets where it was within `memory` seconds.
struct Wander {
    var value = 0.0

    @discardableResult
    mutating func step(_ seconds: Double, memory: Double, _ random: inout SimRandom) -> Double {
        let kept = exp(-seconds / memory)
        value = kept * value + (1 - kept * kept).squareRoot() * random.gauss()
        return value
    }
}

/// The factor of a level in dB.
func amplitude(_ dB: Double) -> Double { pow(10, dB / 20) }
