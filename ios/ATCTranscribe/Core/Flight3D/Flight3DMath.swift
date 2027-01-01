import Foundation

// World frame of one scene epoch: origin at the epoch anchor (a terrain lattice corner) at mean sea level,
// +x east, +y north, +z up, metres, right-handed. z IS orthometric altitude MSL. Earth curvature is not applied.
// Clip space: Metal. x,y in -1...1 with +y up, z in 0...1 (near = 0). Matrices column-major, column vectors.
// Front face = counter-clockwise in NDC with +y up.
//
// Everything here is Double. The picture is narrowed to Float in exactly one place per path (`F3Mat4.write`
// for the matrix, the mesh and ribbon writers for vertices), because a Float carries about 7 digits and a
// scene is 200 km across: narrowing early would move a vertex by metres.

/// A geographic position in degrees. The core's own type, so that no app type crosses into this folder.
struct F3Coord: Equatable, Sendable {
    var latDeg: Double
    var lonDeg: Double
}

/// A horizontal point in the local frame, metres (x east, y north).
struct F3Point2: Equatable, Sendable {
    var x: Double
    var y: Double
}

struct F3Vec3: Equatable, Sendable {
    var x: Double
    var y: Double
    var z: Double

    /// Shorter than this a direction is rounding noise, and dividing by it would turn noise into a unit vector.
    private static let minNormalizableLength = 1.0e-9

    static func + (a: F3Vec3, b: F3Vec3) -> F3Vec3 { F3Vec3(x: a.x + b.x, y: a.y + b.y, z: a.z + b.z) }
    static func - (a: F3Vec3, b: F3Vec3) -> F3Vec3 { F3Vec3(x: a.x - b.x, y: a.y - b.y, z: a.z - b.z) }
    func scaled(_ k: Double) -> F3Vec3 { F3Vec3(x: x * k, y: y * k, z: z * k) }
    func dot(_ o: F3Vec3) -> Double { x * o.x + y * o.y + z * o.z }
    func cross(_ o: F3Vec3) -> F3Vec3 {
        F3Vec3(x: y * o.z - z * o.y, y: z * o.x - x * o.z, z: x * o.y - y * o.x)
    }
    var length: Double { (x * x + y * y + z * z).squareRoot() }
    /// nil when shorter than 1e-9.
    func normalized() -> F3Vec3? {
        let l = length
        guard l.isFinite, l >= Self.minNormalizableLength else { return nil }
        return scaled(1 / l)
    }
}

/// A homogeneous clip-space position, before the divide by w.
struct F3Clip: Equatable, Sendable {
    var x: Double
    var y: Double
    var z: Double
    var w: Double
}

/// 4x4 of Doubles, sixteen stored properties (no heap). Element (row r, column c) is `c<c>r<r>`.
///
/// Stored properties rather than an array on purpose: a matrix is built and multiplied every drawn frame,
/// and an array would allocate each time.
struct F3Mat4: Equatable, Sendable {
    var c0r0: Double, c0r1: Double, c0r2: Double, c0r3: Double
    var c1r0: Double, c1r1: Double, c1r2: Double, c1r3: Double
    var c2r0: Double, c2r1: Double, c2r2: Double, c2r3: Double
    var c3r0: Double, c3r1: Double, c3r2: Double, c3r3: Double

    /// Floats one matrix occupies in a uniform block.
    private static let floatCount = 16

    static let identity = F3Mat4(c0r0: 1, c0r1: 0, c0r2: 0, c0r3: 0,
                                 c1r0: 0, c1r1: 1, c1r2: 0, c1r3: 0,
                                 c2r0: 0, c2r1: 0, c2r2: 1, c2r3: 0,
                                 c3r0: 0, c3r1: 0, c3r2: 0, c3r3: 1)

    /// `a * b` applies b first: (a * b).transform(p) == a.transform(b.transform(p)) for w = 1 points.
    static func * (a: F3Mat4, b: F3Mat4) -> F3Mat4 {
        let c0 = a.applied(b.c0r0, b.c0r1, b.c0r2, b.c0r3)
        let c1 = a.applied(b.c1r0, b.c1r1, b.c1r2, b.c1r3)
        let c2 = a.applied(b.c2r0, b.c2r1, b.c2r2, b.c2r3)
        let c3 = a.applied(b.c3r0, b.c3r1, b.c3r2, b.c3r3)
        return F3Mat4(c0r0: c0.x, c0r1: c0.y, c0r2: c0.z, c0r3: c0.w,
                      c1r0: c1.x, c1r1: c1.y, c1r2: c1.z, c1r3: c1.w,
                      c2r0: c2.x, c2r1: c2.y, c2r2: c2.z, c2r3: c2.w,
                      c3r0: c3.x, c3r1: c3.y, c3r2: c3.z, c3r3: c3.w)
    }

    /// clip = M * (x, y, z, 1).
    func transform(_ p: F3Vec3) -> F3Clip { applied(p.x, p.y, p.z, 1) }

    /// Writes 16 Float32, column-major (c0r0, c0r1, c0r2, c0r3, c1r0, ...), into out[offset ..< offset + 16].
    /// Narrowing to Float happens here and nowhere earlier. No allocation. An array shorter than offset + 16
    /// is left untouched (asserted in debug, guarded in release).
    func write(into out: inout [Float], at offset: Int) {
        let fits = offset >= 0 && out.count - Self.floatCount >= offset
        assert(fits, "the uniform array is sized once by Flight3DFrame.init; a short one is a caller bug")
        guard fits else { return }
        out[offset] = Float(c0r0); out[offset + 1] = Float(c0r1)
        out[offset + 2] = Float(c0r2); out[offset + 3] = Float(c0r3)
        out[offset + 4] = Float(c1r0); out[offset + 5] = Float(c1r1)
        out[offset + 6] = Float(c1r2); out[offset + 7] = Float(c1r3)
        out[offset + 8] = Float(c2r0); out[offset + 9] = Float(c2r1)
        out[offset + 10] = Float(c2r2); out[offset + 11] = Float(c2r3)
        out[offset + 12] = Float(c3r0); out[offset + 13] = Float(c3r1)
        out[offset + 14] = Float(c3r2); out[offset + 15] = Float(c3r3)
        assert(out[offset + 15] == Float(c3r3), "the last element written is the last element of the matrix")
    }

    /// M * (x, y, z, w): the one place the element layout is spelled out, shared by `*` and `transform`.
    private func applied(_ x: Double, _ y: Double, _ z: Double, _ w: Double) -> F3Clip {
        F3Clip(x: c0r0 * x + c1r0 * y + c2r0 * z + c3r0 * w,
               y: c0r1 * x + c1r1 * y + c2r1 * z + c3r1 * w,
               z: c0r2 * x + c1r2 * y + c2r2 * z + c3r2 * w,
               w: c0r3 * x + c1r3 * y + c2r3 * z + c3r3 * w)
    }
}

/// Great-circle helpers on the sphere the app's own maps use. Reimplemented here: the core imports no app type.
///
/// ⚠️ The radius is the 2D map's (3440.065 NM), not WGS84's mean. A distance said in 3D must equal the one
/// the chart says for the same two points, so the two must not drift apart.
enum Flight3DGeo {
    static let earthRadiusM = 6_371_000.38           // 3440.065 NM x 1852
    static let metersPerNm = 1852.0
    static let metersPerFoot = 0.3048
    static let metersPerDegreeLat = 111_194.9332     // earthRadiusM x pi / 180

    private static let radPerDeg = Double.pi / 180

    /// Haversine. A non-finite coordinate is asserted and gives `.infinity`, so it is never inside any radius.
    static func distanceNm(_ a: F3Coord, _ b: F3Coord) -> Double {
        let finite = isFinite(a) && isFinite(b)
        assert(finite, "a non-finite coordinate must not reach the core")
        guard finite else { return .infinity }
        let la1 = a.latDeg * radPerDeg, la2 = b.latDeg * radPerDeg
        let dLa = (b.latDeg - a.latDeg) * radPerDeg, dLo = (b.lonDeg - a.lonDeg) * radPerDeg
        let h = sin(dLa / 2) * sin(dLa / 2) + cos(la1) * cos(la2) * sin(dLo / 2) * sin(dLo / 2)
        let nm = 2 * earthRadiusM / metersPerNm * asin(min(1, h.squareRoot()))
        assert(nm >= 0, "a distance is never negative")
        return nm
    }

    /// Initial great-circle bearing, TRUE, 0..<360. A non-finite coordinate is asserted and gives 0.
    static func bearingDeg(from a: F3Coord, to b: F3Coord) -> Double {
        let finite = isFinite(a) && isFinite(b)
        assert(finite, "a non-finite coordinate must not reach the core")
        guard finite else { return 0 }
        let la1 = a.latDeg * radPerDeg, la2 = b.latDeg * radPerDeg
        let dLo = (b.lonDeg - a.lonDeg) * radPerDeg
        let y = sin(dLo) * cos(la2)
        let x = cos(la1) * sin(la2) - sin(la1) * cos(la2) * cos(dLo)
        let deg = wrap360(atan2(y, x) / radPerDeg)
        assert(deg >= 0 && deg < 360, "a bearing is reported in 0..<360")
        return deg
    }

    /// The point `distanceNm` along TRUE `bearingDeg` from `a`: the inverse of the two functions above on the
    /// same sphere. A non-finite argument is asserted and returns `a` unmoved.
    static func destination(from a: F3Coord, bearingDeg: Double, distanceNm: Double) -> F3Coord {
        let finite = isFinite(a) && bearingDeg.isFinite && distanceNm.isFinite
        assert(finite, "a non-finite argument must not reach the core")
        guard finite else { return a }
        let d = distanceNm * metersPerNm / earthRadiusM, brg = bearingDeg * radPerDeg
        let la1 = a.latDeg * radPerDeg, lo1 = a.lonDeg * radPerDeg
        let la2 = asin(min(1, max(-1, sin(la1) * cos(d) + cos(la1) * sin(d) * cos(brg))))
        let lo2 = lo1 + atan2(sin(brg) * sin(d) * cos(la1), cos(d) - sin(la1) * sin(la2))
        let out = F3Coord(latDeg: la2 / radPerDeg, lonDeg: wrap180(lo2 / radPerDeg))
        assert(isFinite(out), "the direct solution of finite arguments is finite")
        return out
    }

    /// -180..<180. A value already in range is returned bit for bit, which keeps the local frame's round trip
    /// exact. A non-finite angle is asserted and gives 0.
    static func wrap180(_ deg: Double) -> Double {
        assert(deg.isFinite, "a non-finite angle must not reach the core")
        guard deg.isFinite else { return 0 }
        if deg >= -180 && deg < 180 { return deg }
        let out = wrap360(deg + 180) - 180
        assert(out >= -180 && out < 180, "wrap180 answers in -180..<180")
        return out
    }

    /// 0..<360. A non-finite angle is asserted and gives 0.
    static func wrap360(_ deg: Double) -> Double {
        assert(deg.isFinite, "a non-finite angle must not reach the core")
        guard deg.isFinite else { return 0 }
        if deg >= 0 && deg < 360 { return deg }
        let r = deg.truncatingRemainder(dividingBy: 360)
        // A tiny negative remainder plus 360 rounds to exactly 360, which is outside the promised range.
        let out = r < 0 ? (r + 360 < 360 ? r + 360 : 0) : r
        assert(out >= 0 && out < 360, "wrap360 answers in 0..<360")
        return out
    }

    private static func isFinite(_ c: F3Coord) -> Bool { c.latDeg.isFinite && c.lonDeg.isFinite }
}

/// Equirectangular frame about the epoch anchor: x = (lon - lon0) x metersPerDegreeLon, y = (lat - lat0) x
/// metersPerDegreeLat, z = altitude. Exactly invertible; the terrain lattice is an exact rectangular grid in it.
/// East-west scale error away from the anchor latitude is tan(lat0) x dLat (1.5 % at 49 N, 46 NM north): stated
/// in the spec, and everything drawn goes through this one mapping so relative positions agree.
struct Flight3DLocalFrame: Equatable, Sendable {
    let anchor: F3Coord
    let metersPerDegreeLon: Double

    /// Beyond this latitude a degree of longitude is too short to divide by safely. The terrain grid ends at
    /// 50 N, so the bound is never met by real data; it exists so that `coord` cannot divide by zero.
    private static let maxAnchorLatDeg = 85.0

    /// An anchor beyond 85 degrees of latitude (a real place, so not asserted) is moved to 85; a non-finite
    /// one is asserted and its bad value taken as 0. Either way the frame is always invertible.
    init(anchor: F3Coord) {
        let finite = anchor.latDeg.isFinite && anchor.lonDeg.isFinite
        assert(finite, "a non-finite anchor must not reach the core")
        let lat = anchor.latDeg.isFinite ? min(max(anchor.latDeg, -Self.maxAnchorLatDeg), Self.maxAnchorLatDeg) : 0
        let lon = anchor.lonDeg.isFinite ? anchor.lonDeg : 0
        self.anchor = F3Coord(latDeg: lat, lonDeg: lon)
        self.metersPerDegreeLon = Flight3DGeo.metersPerDegreeLat * cos(lat * .pi / 180)
        assert(metersPerDegreeLon > 0, "the east-west scale must be invertible")
    }

    /// A non-finite coordinate is asserted and drawn at the anchor: a finite wrong point spoils one glyph,
    /// a NaN in a vertex buffer can spoil the whole batch.
    func world(_ c: F3Coord, altitudeM: Double) -> F3Vec3 {
        let finite = c.latDeg.isFinite && c.lonDeg.isFinite
        assert(finite, "a non-finite coordinate must not reach the core")
        guard finite else { return F3Vec3(x: 0, y: 0, z: altitudeM) }
        let out = F3Vec3(x: Flight3DGeo.wrap180(c.lonDeg - anchor.lonDeg) * metersPerDegreeLon,
                         y: (c.latDeg - anchor.latDeg) * Flight3DGeo.metersPerDegreeLat,
                         z: altitudeM)
        assert(out.x.isFinite && out.y.isFinite, "a finite coordinate maps to a finite point")
        return out
    }

    /// The exact inverse of `world`. A non-finite x or y is asserted and gives the anchor.
    func coord(x: Double, y: Double) -> F3Coord {
        assert(x.isFinite && y.isFinite, "a non-finite world point must not reach the core")
        guard x.isFinite, y.isFinite else { return anchor }
        let out = F3Coord(latDeg: anchor.latDeg + y / Flight3DGeo.metersPerDegreeLat,
                          lonDeg: Flight3DGeo.wrap180(anchor.lonDeg + x / metersPerDegreeLon))
        assert(out.latDeg.isFinite && out.lonDeg >= -180 && out.lonDeg < 180, "a finite point maps to a longitude in range")
        return out
    }

    /// Unit horizontal vector for a TRUE course: (sin, cos, 0).
    static func direction(trueDeg: Double) -> F3Vec3 {
        let rad = trueDeg * .pi / 180
        return F3Vec3(x: sin(rad), y: cos(rad), z: 0)
    }
}

enum Flight3DProjection {
    /// The horizontal half field of view the picture keeps on a wide screen, and the bounds of the vertical
    /// one: a phone held upright would otherwise get a fisheye, a wide tablet a telescope.
    private static let horizontalHalfFovDeg = 25.0
    private static let fovMinDeg = 40.0
    private static let fovMaxDeg = 75.0
    private static let perspectiveFovMinDeg = 1.0
    private static let perspectiveFovMaxDeg = 120.0
    /// Straight up or down the view matrix has no "right": the pitch stops one degree short.
    private static let maxPitchDeg = 89.0
    /// One step of a 32-bit float depth value near the far plane (2^-24).
    private static let depthStep = 1.0 / 16_777_216.0
    private static let radPerDeg = Double.pi / 180

    /// Right-handed view space, camera looks down -z, +x right, +y up. Columns:
    /// (f/aspect,0,0,0) (0,f,0,0) (0,0,far/(near-far),-1) (0,0,near*far/(near-far),0), f = 1/tan(fovY/2).
    /// Arguments outside 0 < nearM < farM, aspect > 0, 1 <= fovYDeg <= 120 are asserted and return `identity`.
    static func perspective(fovYDeg: Double, aspect: Double, nearM: Double, farM: Double) -> F3Mat4 {
        let ok = nearM > 0 && nearM < farM && farM.isFinite && aspect > 0 && aspect.isFinite
            && fovYDeg >= perspectiveFovMinDeg && fovYDeg <= perspectiveFovMaxDeg
        assert(ok, "perspective needs 0 < near < far, aspect > 0 and 1 <= fovY <= 120")
        guard ok else { return .identity }
        let f = 1 / tan(fovYDeg * radPerDeg / 2)
        let span = nearM - farM
        let m = F3Mat4(c0r0: f / aspect, c0r1: 0, c0r2: 0, c0r3: 0,
                       c1r0: 0, c1r1: f, c1r2: 0, c1r3: 0,
                       c2r0: 0, c2r1: 0, c2r2: farM / span, c2r3: -1,
                       c3r0: 0, c3r1: 0, c3r2: nearM * farM / span, c3r3: 0)
        assert(m.c0r0.isFinite && m.c2r2 < 0, "depth must fall from 0 at near to 1 at far")
        return m
    }

    /// View matrix for an eye looking along TRUE azimuth yawDeg, pitched pitchDownDeg below the horizon.
    /// There is no roll argument: the camera cannot roll. pitchDownDeg is clamped to -89...89 (asserted).
    /// A non-finite argument is asserted and returns `identity`.
    static func view(eye: F3Vec3, yawDeg: Double, pitchDownDeg: Double) -> F3Mat4 {
        let finite = eye.x.isFinite && eye.y.isFinite && eye.z.isFinite && yawDeg.isFinite && pitchDownDeg.isFinite
        assert(finite, "a non-finite eye or angle must not reach the core")
        assert(!finite || abs(pitchDownDeg) <= maxPitchDeg, "the camera never looks straight up or down")
        guard finite else { return .identity }
        let p = min(max(pitchDownDeg, -maxPitchDeg), maxPitchDeg) * radPerDeg
        let y = yawDeg * radPerDeg
        let fwd = F3Vec3(x: cos(p) * sin(y), y: cos(p) * cos(y), z: -sin(p))
        let right = F3Vec3(x: cos(y), y: -sin(y), z: 0)
        let up = right.cross(fwd)
        assert(up.z > 0, "up keeps a positive z: the horizon is level and the sky is at the top")
        return F3Mat4(c0r0: right.x, c0r1: up.x, c0r2: -fwd.x, c0r3: 0,
                      c1r0: right.y, c1r1: up.y, c1r2: -fwd.y, c1r3: 0,
                      c2r0: right.z, c2r1: up.z, c2r2: -fwd.z, c2r3: 0,
                      c3r0: -right.dot(eye), c3r1: -up.dot(eye), c3r2: fwd.dot(eye), c3r3: 1)
    }

    /// clamp(2 atan(tan(25 deg) / aspect), 40, 75). An aspect that is not a positive number (a view with no
    /// size yet, which is a normal state and so is not asserted) gives 75, the limit as the view narrows.
    static func fovYDeg(aspect: Double) -> Double {
        guard aspect > 0, aspect.isFinite else { return fovMaxDeg }
        let raw = 2 * atan(tan(horizontalHalfFovDeg * radPerDeg) / aspect) / radPerDeg
        let deg = min(max(raw, fovMinDeg), fovMaxDeg)
        assert(deg >= fovMinDeg && deg <= fovMaxDeg, "the field of view stays inside its clamps")
        return deg
    }

    /// Height to raise something drawn ON the surface so the depth buffer separates it from the terrain:
    /// max(minM, 2 x d x d x 2^-24 / nearM), d = distance from the eye. Route, ground rings, stalk feet and
    /// ground rims all use this one function.
    ///
    /// Why that formula: with far much greater than near, depth is about 1 - near / d, so one float step of
    /// depth is d x d x 2^-24 / near metres of distance; twice that is always more than one step.
    /// A near plane that is not positive, or a non-finite distance, is asserted and gives `minM`.
    static func depthLiftM(distanceM: Double, nearM: Double, minM: Double) -> Double {
        let ok = nearM > 0 && distanceM.isFinite
        assert(ok && minM >= 0, "depth lift needs a positive near plane, a finite distance and a floor >= 0")
        guard ok else { return minM }
        let lift = max(minM, 2 * distanceM * distanceM * depthStep / nearM)
        assert(lift >= minM, "the lift is never under its floor")
        return lift
    }
}

struct Flight3DViewport: Equatable, Sendable {
    var widthPt: Double
    var heightPt: Double
    var scale: Double                                // drawable pixels per point (after the pixel budget)
    var topInsetPt: Double                           // opaque chrome over the view: labels stay out of the insets
    var bottomInsetPt: Double                        // and the camera frames the band between them

    /// Largest drawable edge any current device gives a texture; also keeps the Int conversion from trapping.
    private static let maxEdgePx = 16_384.0
    /// At or behind the eye a point has no place on screen.
    private static let minClipW = 1.0e-6

    /// max(heightPt - topInsetPt - bottomInsetPt, 1). Never under 1, so the framing can divide by it even when
    /// the chrome covers the whole view.
    var bandHeightPt: Double {
        let band = heightPt - topInsetPt - bottomInsetPt
        return band > 1 ? band : 1
    }
    /// Int((widthPt * scale).rounded()), at least 1 (and never more than a texture edge can be, so a wild
    /// size cannot trap the conversion).
    var widthPx: Int { Self.pixels(widthPt * scale) }
    var heightPx: Int { Self.pixels(heightPt * scale) }
    /// widthPt / heightPt. A view with no height yet (a normal state) reports 1, so nothing divides by zero;
    /// callers that must not draw into such a view test its size, not this.
    var aspect: Double { heightPt > 0 && widthPt.isFinite ? widthPt / heightPt : 1 }

    /// View points, origin top-left, y down. nil when w <= 1e-6 or z outside 0...w.
    ///
    /// Also nil for a clip position that is not a number and for a view whose size is negative or not a
    /// number (asserted: a view not yet laid out has size 0, never less), so no label is placed from nonsense.
    func point(_ c: F3Clip) -> (xPt: Double, yPt: Double)? {
        assert(widthPt >= 0 && heightPt >= 0, "a view has no negative size")
        // Written so that a NaN fails every comparison and is refused.
        guard widthPt >= 0, heightPt >= 0, c.w > Self.minClipW, c.z >= 0, c.z <= c.w else { return nil }
        let xPt = (c.x / c.w * 0.5 + 0.5) * widthPt
        let yPt = (0.5 - c.y / c.w * 0.5) * heightPt
        guard xPt.isFinite, yPt.isFinite else { return nil }
        assert(Self.minClipW > 0, "the divide above needs w kept away from zero")
        return (xPt, yPt)
    }

    private static func pixels(_ raw: Double) -> Int {
        let px = raw.rounded()
        guard px.isFinite, px >= 1 else { return 1 }
        return Int(min(px, maxEdgePx))
    }
}
