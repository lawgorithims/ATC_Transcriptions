import Foundation

/// Looks in the order they came, at most `capacity` of them: when it is full, the oldest goes.
///
/// CODING STANDARD: Power of Ten. The storage is allocated once and never grows.
struct LookList {
    let capacity: Int
    private var items: [EngineLook]
    private(set) var count = 0

    init(capacity: Int) {
        precondition(capacity > 0, "a list needs room")
        self.capacity = capacity
        items = [EngineLook](repeating: EngineLook(), count: capacity)
        assert(items.count == capacity)
    }

    subscript(i: Int) -> EngineLook {
        precondition(i >= 0 && i < count, "no look there")
        return items[i]
    }

    var last: EngineLook? { count > 0 ? items[count - 1] : nil }

    mutating func add(_ look: EngineLook) {
        if count == capacity { remove(at: 0) }
        items[count] = look
        count += 1
        assert(count <= capacity)
    }

    mutating func remove(at gone: Int) {
        guard gone >= 0, gone < count else { return }
        for i in gone..<count - 1 { items[i] = items[i + 1] }
        count -= 1
        assert(count >= 0)
    }

    mutating func removeAll() { count = 0 }

    /// Change each look in its place.
    mutating func update(_ change: (inout EngineLook) -> Void) {
        for i in 0..<count { change(&items[i]) }
        assert(count <= capacity)
    }

    /// Keep the looks that `isWanted`, in their order.
    mutating func keep(where isWanted: (EngineLook) -> Bool) {
        var kept = 0
        for i in 0..<count where isWanted(items[i]) {
            if kept != i { items[kept] = items[i] }
            kept += 1
        }
        assert(kept <= count)
        count = kept
    }

    /// The middle of `value` over the last `n` looks, or `share` of the way up. NaN when there are none.
    func quantile(_ share: Double, last n: Int, of value: (EngineLook) -> Double) -> Double {
        var sorted = LookList.scratch, m = 0
        for i in max(0, count - min(n, LookList.scratchSize))..<count {
            var at = m
            let v = value(items[i])
            while at > 0 && sorted[at - 1] > v { sorted[at] = sorted[at - 1]; at -= 1 }
            sorted[at] = v
            m += 1
        }
        guard m > 0 else { return .nan }
        let at = share * Double(m - 1), k = min(Int(at), m - 1), next = min(k + 1, m - 1)
        assert(share >= 0 && share <= 1)
        return sorted[k] + (at - Double(k)) * (sorted[next] - sorted[k])
    }

    private static let scratchSize = 32
    private static let scratch = SIMD32<Double>(repeating: 0)
}

/// The last five numbers, and the middle one of them.
struct LastNumbers {
    private static let most = 5
    private var kept = SIMD8<Double>(repeating: .infinity)
    private var count = 0, next = 0

    mutating func add(_ x: Double) {
        kept[next] = x
        next = (next + 1) % LastNumbers.most
        count = min(count + 1, LastNumbers.most)
        assert(next < LastNumbers.most && count > 0)
    }

    mutating func clear() {
        kept = SIMD8(repeating: .infinity)
        count = 0
        next = 0
    }

    /// Of an even number of them the higher of the two in the middle. Not a number when there are none.
    var middle: Double {
        guard count > 0 else { return .nan }
        var sorted = SIMD8<Double>(repeating: .infinity)
        for i in 0..<count {
            var at = i
            while at > 0 && sorted[at - 1] > kept[i] { sorted[at] = sorted[at - 1]; at -= 1 }
            sorted[at] = kept[i]
        }
        assert(sorted[0] <= sorted[count / 2])
        return sorted[count / 2]
    }
}

/// The mean of several looks, by strength only: where in the turn each tone peaks does not count.
struct LookMean: Equatable {
    static let most = 32
    private(set) var count = 0
    private(set) var inBand = HalfOrders(repeating: 1)
    private var powerSum = HalfOrders.zero, noiseSum = HalfOrders.zero
    private var levels = SIMD32<Double>(repeating: 0), rpms = SIMD32<Double>(repeating: 0)
    /// Of the newest look in it.
    private(set) var time = -Double.infinity

    init() {}

    /// The last `n` looks of a list.
    init(_ list: LookList, last n: Int) {
        for i in max(0, list.count - n)..<list.count { add(list[i]) }
        assert(count <= max(0, n))
    }

    mutating func add(_ look: EngineLook) {
        guard count < LookMean.most else { return }
        powerSum += look.power
        noiseSum += look.noise
        inBand *= look.inBand
        levels[count] = look.levelDB
        rpms[count] = look.rpm
        time = max(time, look.time)
        count += 1
        assert(count <= LookMean.most)
    }

    var power: HalfOrders { powerSum / Float(max(count, 1)) }
    /// How far the mean strength of a line can be off for the noise alone.
    var noise: HalfOrders { noiseSum / Float(max(count, 1)) / Float(max(count, 1)).squareRoot() }
    /// The middle ones of its looks.
    var levelDB: Double { LookMean.middle(levels, count) }
    var rpm: Double { LookMean.middle(rpms, count) }

    private static func middle(_ v: SIMD32<Double>, _ n: Int) -> Double {
        guard n > 0 else { return .nan }
        var s = v
        for i in 1..<max(n, 2) where i < n {
            var at = i
            while at > 0 && s[at - 1] > v[i] { s[at] = s[at - 1]; at -= 1 }
            s[at] = v[i]
        }
        assert(n <= most && s[0] <= s[n - 1])
        return (s[(n - 1) / 2] + s[n / 2]) / 2
    }
}

/// The best few of many, each with its number; the smaller the mark, the better.
struct LookRanking {
    static let most = 12
    private var marks = SIMD16<Double>(repeating: .infinity)
    private var numbers = SIMD16<Int32>(repeating: -1)
    private(set) var count = 0

    subscript(i: Int) -> Int {
        precondition(i >= 0 && i < count, "nothing in that place")
        return Int(numbers[i])
    }

    /// Among equals, the first stays in front.
    mutating func offer(_ number: Int, mark: Double) {
        assert(number >= 0 && mark.isFinite)
        guard count < LookRanking.most || mark < marks[count - 1] else { return }
        var at = min(count, LookRanking.most - 1)
        while at > 0 && marks[at - 1] > mark { marks[at] = marks[at - 1]; numbers[at] = numbers[at - 1]; at -= 1 }
        marks[at] = mark
        numbers[at] = Int32(number)
        count = min(count + 1, LookRanking.most)
        assert(at < count)
    }
}

/// The last few answers to a yes-or-no question.
struct LastAnswers {
    let capacity: Int
    private var bits: UInt32 = 0

    init(_ capacity: Int) {
        precondition(capacity > 0 && capacity < 32, "a few answers")
        self.capacity = capacity
    }

    var yes: Int { bits.nonzeroBitCount }

    mutating func add(_ answer: Bool) {
        bits = ((bits << 1) | (answer ? 1 : 0)) & ((1 << UInt32(capacity)) - 1)
        assert(yes <= capacity)
    }

    mutating func clear() { bits = 0 }
}
