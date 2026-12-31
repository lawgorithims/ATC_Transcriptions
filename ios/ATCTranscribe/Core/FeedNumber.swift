import Foundation

/// The one gate for a number that arrives from outside: a traffic feed, a Stratux on the local Wi-Fi,
/// the device's GPS, a downloaded database.
///
/// `Int(_:)` stops the app on a `Double` that is not finite or does not fit, and JSON can carry 1e300 in
/// a field that is normally 7,100. So a value no aircraft can have is read as "not known" here, where it
/// enters, and every conversion after that is safe. The exact limits matter less than having some.
enum FeedNumber {

    /// `v` when it is a real number inside `range`, else nil.
    static func within(_ v: Double?, _ range: ClosedRange<Double>) -> Double? {
        guard let v, v.isFinite, range.contains(v) else { return nil }
        return v
    }

    /// Feet above sea level, whole. nil outside what any aircraft or its altimeter can report.
    static func altitudeFt(_ v: Double?) -> Int? { within(v, altitudeRangeFt).map { Int($0) } }

    static func speedKt(_ v: Double?) -> Double? { within(v, 0...5_000) }
    static func verticalRateFpm(_ v: Double?) -> Double? { within(v, -50_000...50_000) }
    static func trackDeg(_ v: Double?) -> Double? { within(v, 0...360) }
    /// Half way round the earth is the furthest anything can be.
    static func distanceNm(_ v: Double?) -> Double? { within(v, 0...10_800) }

    /// Both halves or neither: one good half of a position is not a position.
    static func coordinate(lat: Double?, lon: Double?) -> Coord? {
        guard let lat = within(lat, -90...90), let lon = within(lon, -180...180) else { return nil }
        return Coord(lat: lat, lon: lon)
    }

    /// A number out of a database. Wide enough for every column the app reads, and far inside `Int`.
    static func stored(_ v: Double) -> Double? { within(v, -1e9...1e9) }

    static let altitudeRangeFt: ClosedRange<Double> = -2_000...100_000
}
