import Foundation

enum Flight3DTheme: String, Sendable { case cockpit, day, night }

enum Flight3DAirspaceClass: String, Sendable, CaseIterable {
    case b = "B", c = "C", d = "D", r = "R", p = "P", w = "W", a = "A", moa = "MOA", tfr = "TFR"

    /// 0 = most restrictive. TFR, P, R, B, C, W, MOA, A, D (the 2D map's order).
    var safetyRank: Int {
        switch self {
        case .tfr: return 0
        case .p: return 1
        case .r: return 2
        case .b: return 3
        case .c: return 4
        case .w: return 5
        case .moa: return 6
        case .a: return 7
        case .d: return 8
        }
    }

    /// TFR, P, R: drawn after every other volume, thicker rim, safety label kind.
    var isSafetyGroup: Bool { self == .tfr || self == .p || self == .r }

    /// W, A, MOA: rims and label only, no fill.
    var isOutlineOnly: Bool { self == .w || self == .a || self == .moa }
}

enum Flight3DIntegrity: Int, Sendable { case normal, caution, warning }

/// The colours of one theme, as a value handed to whoever draws. The core never reads a theme global, so a
/// scene built for one theme cannot pick up another's colours half way through.
///
/// The airspace tables are COPIES of the 2D map's (day and cockpit: the chart's class colours; night: the
/// house night table), because the core may not name the app's types. A Mac-side test compares the copies
/// with the originals, so a change there fails here instead of drifting.
///
/// ⚠️ Night rule: every colour this type can return in the night theme has r >= g, r >= b and b <= 0.40, to
/// protect dark adaptation. Mixes and shades of colours that pass also pass, so the rule only has to hold
/// for the tables below. A new night colour that breaks it fails `testNightPaletteObeysNightRule`.
///
/// No safety distinction rests on hue alone: caution is hatched and warning solid in every theme
/// (`cautionHatchLow`), so the two still differ where the night table makes them both red.
struct Flight3DPalette: Equatable, Sendable {
    let theme: Flight3DTheme
    let sky: Flight3DColor                           // clear colour and haze colour
    let grid: Flight3DColor
    let caution: Flight3DColor
    let warning: Flight3DColor
    let cautionHatchLow: Float                       // 0.35: caution is hatched in EVERY theme, warning is solid
    let traffic: Flight3DColor
    let route: Flight3DColor
    let lastKnown: Flight3DColor
    let labelText: Flight3DColor
    let labelDim: Flight3DColor
    let rangeRing: Flight3DColor

    static func make(_ theme: Flight3DTheme) -> Flight3DPalette {
        switch theme {
        case .day:
            return Flight3DPalette(
                theme: .day, sky: rgb(hex: 0xC9D6E0), grid: rgb(0.10, 0.12, 0.14),
                caution: rgb(1.00, 0.75, 0.10), warning: rgb(0.90, 0.12, 0.10), cautionHatchLow: hatchLow,
                traffic: rgb(hex: 0xFF9500), route: rgb(hex: 0xF23D9E), lastKnown: rgb(0.55, 0.57, 0.60),
                labelText: rgb(0.05, 0.07, 0.09), labelDim: rgb(0.30, 0.33, 0.36), rangeRing: rgb(0.20, 0.22, 0.25))
        case .cockpit:
            return Flight3DPalette(
                theme: .cockpit, sky: rgb(hex: 0x0E151C), grid: rgb(0.80, 0.84, 0.88),
                caution: rgb(1.00, 0.75, 0.10), warning: rgb(0.90, 0.12, 0.10), cautionHatchLow: hatchLow,
                traffic: rgb(hex: 0xFF9500), route: rgb(hex: 0xF23D9E), lastKnown: rgb(0.55, 0.57, 0.60),
                labelText: rgb(0.92, 0.94, 0.96), labelDim: rgb(0.62, 0.66, 0.70), rangeRing: rgb(0.70, 0.74, 0.78))
        case .night:
            return Flight3DPalette(
                theme: .night, sky: rgb(hex: 0x000000), grid: rgb(0.45, 0.08, 0.05),
                caution: rgb(0.55, 0.16, 0.00), warning: rgb(0.95, 0.10, 0.05), cautionHatchLow: hatchLow,
                traffic: rgb(hex: 0xE06018), route: rgb(hex: 0xFF5A3C), lastKnown: rgb(0.50, 0.20, 0.15),
                labelText: rgb(0.95, 0.35, 0.25), labelDim: rgb(0.60, 0.22, 0.16), rangeRing: rgb(0.55, 0.15, 0.10))
        }
    }

    /// Hypsometric tint for a height, alpha 1. Day: linear between the stops below, held flat outside them.
    /// Cockpit: the day tint darkened. Night: a red ramp, so relief still reads without any green or blue.
    /// A non-finite height (the surface's no-data value, which a mesh builder may meet while colouring every
    /// corner) is tinted as sea level and not asserted: no triangle is drawn there, so the colour is never seen.
    func terrainTint(heightM: Double) -> Flight3DColor {
        let h = heightM.isFinite ? heightM : 0
        let tint: Flight3DColor
        switch theme {
        case .day: tint = Self.dayTint(heightM: h)
        case .cockpit: tint = Self.dayTint(heightM: h).scaled(Self.cockpitTintScale)
        case .night:
            let t = Float(min(max(h / Self.nightRampTopM, 0), 1))
            tint = Flight3DColor(r: Self.nightRampBase + Self.nightRampGain * t, g: 0, b: 0, a: 1)
        }
        assert(tint.r >= 0 && tint.r <= 1 && tint.g >= 0 && tint.g <= 1 && tint.b >= 0 && tint.b <= 1,
               "a tint is a display colour")
        assert(theme != .night || Self.passesNightRule(tint), "the night ramp holds no green and no blue")
        return tint
    }

    func airspace(_ cls: Flight3DAirspaceClass) -> Flight3DColor {
        theme == .night ? Self.nightAirspace(cls) : Self.chartAirspace(cls)
    }

    /// The ownship's own colour is its integrity state. Caution and warning keep the app's amber and red in
    /// every theme; the integrity rings carry the same state as a shape.
    func ownship(_ integrity: Flight3DIntegrity) -> Flight3DColor {
        switch integrity {
        case .normal: return theme == .night ? Self.rgb(0.95, 0.55, 0.35) : Self.rgb(0.20, 0.55, 1.00)
        case .caution: return Self.rgb(1.00, 0.58, 0.00)
        case .warning: return Self.rgb(1.00, 0.23, 0.19)
        }
    }

    /// Every colour this palette can put on screen (for the night-rule and sky tests).
    /// The terrain tint is a continuum and is not listed; the tests sample it.
    var allColors: [Flight3DColor] {
        var out = [sky, grid, caution, warning, traffic, route, lastKnown, labelText, labelDim, rangeRing,
                   ownship(.normal), ownship(.caution), ownship(.warning)]
        for cls in Flight3DAirspaceClass.allCases { out.append(airspace(cls)) }
        assert(out.count == Self.fixedColorCount + Flight3DAirspaceClass.allCases.count,
               "a colour added to the palette must be added here, or the night-rule test cannot see it")
        return out
    }

    /// Night rule: r >= g, r >= b and b <= 0.40.
    static func passesNightRule(_ c: Flight3DColor) -> Bool {
        c.r >= c.g && c.r >= c.b && c.b <= nightMaxBlue
    }

    // MARK: Tables

    private static let hatchLow: Float = 0.35
    private static let nightMaxBlue: Float = 0.40
    private static let cockpitTintScale: Float = 0.62
    private static let nightRampTopM = 4_000.0
    private static let nightRampBase: Float = 0.07
    private static let nightRampGain: Float = 0.20
    /// The ten stored colours and the three ownship states.
    private static let fixedColorCount = 13

    /// Day tint stops, lowest first: green lowland, dry upland, brown slopes, grey rock, snow.
    private static let dayTintStops: [(heightM: Double, color: Flight3DColor)] = [
        (0, rgb(0.36, 0.47, 0.38)), (300, rgb(0.42, 0.52, 0.33)), (900, rgb(0.62, 0.58, 0.37)),
        (1_800, rgb(0.58, 0.45, 0.30)), (2_800, rgb(0.56, 0.53, 0.50)), (4_000, rgb(0.93, 0.93, 0.94)),
    ]

    private static func dayTint(heightM: Double) -> Flight3DColor {
        let stops = dayTintStops
        assert(stops.count >= 2, "a ramp needs two stops")
        guard let first = stops.first, let last = stops.last else { return rgb(0, 0, 0) }
        if heightM <= first.heightM { return first.color }
        if heightM >= last.heightM { return last.color }
        var lower = first
        for upper in stops.dropFirst() {
            if heightM <= upper.heightM {
                let t = Float((heightM - lower.heightM) / (upper.heightM - lower.heightM))
                assert(t >= 0 && t <= 1, "the height lies between the two stops")
                return Flight3DColor(r: lower.color.r + (upper.color.r - lower.color.r) * t,
                                     g: lower.color.g + (upper.color.g - lower.color.g) * t,
                                     b: lower.color.b + (upper.color.b - lower.color.b) * t, a: 1)
            }
            lower = upper
        }
        return last.color
    }

    /// The 2D chart's class colours (day and cockpit themes).
    private static func chartAirspace(_ cls: Flight3DAirspaceClass) -> Flight3DColor {
        switch cls {
        case .b, .d: return rgb(0.18, 0.44, 0.93)
        case .c: return rgb(0.76, 0.09, 0.36)
        case .tfr: return rgb(0.97, 0.08, 0.20)
        case .r: return rgb(0.86, 0.13, 0.13)
        case .p: return rgb(0.63, 0.00, 0.00)
        case .w: return rgb(0.91, 0.34, 0.11)
        case .a: return rgb(0.80, 0.60, 0.00)
        case .moa: return rgb(0.56, 0.22, 0.78)
        }
    }

    /// The house night table: warm and dim, with the TFR the brightest mark on the picture.
    private static func nightAirspace(_ cls: Flight3DAirspaceClass) -> Flight3DColor {
        switch cls {
        case .b, .d: return rgb(hex: 0x8A4A26)
        case .c: return rgb(hex: 0xB04058)
        case .tfr: return rgb(hex: 0xFF3B30)
        case .r: return rgb(hex: 0xD0392A)
        case .p: return rgb(hex: 0x8F1010)
        case .w: return rgb(hex: 0xC85A30)
        case .a: return rgb(hex: 0xA0701F)
        case .moa: return rgb(hex: 0x7E4A62)
        }
    }

    private static func rgb(_ r: Float, _ g: Float, _ b: Float) -> Flight3DColor {
        Flight3DColor(r: r, g: g, b: b, a: 1)
    }

    private static func rgb(hex: UInt32) -> Flight3DColor { Flight3DColor(hex: hex, alpha: 1) }
}
