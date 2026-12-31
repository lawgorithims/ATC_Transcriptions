import Foundation

/// A saved aircraft the pilot flies — selectable from the flight-plan bar's callsign box (the
/// ForeFlight-style "pick another aircraft you have on file"). Carries the planning performance
/// numbers the trip-stats row needs (cruise speed → ETE/ETA, burn → fuel). Selecting a profile
/// copies `callsign`/`type` into the filed `FlightPlan`, which is what the EFB ownship gate and
/// corrector grounding read — the profile list itself is just the pilot's hangar.
struct AircraftProfile: Codable, Equatable, Identifiable {
    var id = UUID()
    var callsign = ""        // tail / callsign, e.g. "N8925T"
    var type = ""            // e.g. "Piper Seneca"
    var cruiseKts: Int?      // planned cruise TAS — nil until the pilot fills it in
    var burnGPH: Double?     // planned fuel burn — nil until filled in
    // Engine-out numbers for the NRST glide engine. Optional so profiles saved before these fields
    // existed still decode (the established back-compat pattern for this UserDefaults JSON blob);
    // nil falls back to `NearestAirports.defaultGlideRatio` — deliberately conservative.
    var glideRatio: Double?  // best-glide L/D, e.g. 9.0 for a C172 (POH figure, still air)
    var bestGlideKts: Int?   // best-glide speed — display only, the ratio does the math

    // Landing performance, for the off-field landability layer. Optional on the same back-compat
    // rule as the glide fields above: a profile saved before these existed must still decode.
    //
    // WHY THESE AND NOT bestGlideKts. The landability compiler was reading `bestGlideKts` AS Vref,
    // and they are different numbers — best glide is flown well above approach speed, and the gap
    // widens with the airplane. It errs safe (a faster assumed touchdown is less tolerant of
    // surface and slope), but "less wrong in the safe direction" is not the same as right, and it
    // meant a pilot who entered their real numbers still got a borrowed one.
    /// Approach/threshold speed, knots — what the airplane actually crosses the fence at.
    var vRefKts: Int?
    /// Total landing distance over a 50 ft obstacle, feet, at max landing weight on a dry paved
    /// runway at sea level (the POH's book number).
    ///
    /// OVER-50-FT, NOT GROUND ROLL, on purpose. An unprepared field has a fence, a berm or trees at
    /// the approach end far more often than it has a clear threshold, and ground roll silently omits
    /// the part of the landing that the obstruction governs.
    var landingOver50Ft: Double?

    // Airframe facts. Optional on the same back-compat rule: a profile saved before these existed
    // must still decode, so every one is `nil` for older entries rather than a fabricated default.
    /// Max gross weight, pounds.
    var mtowLb: Int?
    /// Wingspan in feet — ROTOR DIAMETER for a rotorcraft.
    var spanFt: Double?

    /// Whether this is a helicopter or gyroplane.
    ///
    /// ⚠️ NOT COSMETIC. Autorotation descends at roughly 4:1 — far steeper than any airplane — but
    /// touches down in a fraction of the ground. The landability layer's required-run model is
    /// built on fixed-wing landing distance and does not describe that, so this flag exists to let
    /// the UI say which numbers do not apply rather than quietly scoring a helicopter as a very bad
    /// glider that needs a runway.
    var isRotorcraft: Bool?

    /// What this aircraft can put down on.
    ///
    /// ⚠️ THREE STATES, NOT A BOOLEAN, AND THAT IS THE WHOLE POINT. The nearest-airport list exists
    /// to answer "where can I put it down", and the three answers genuinely differ: a landplane must
    /// not be offered water, a STRAIGHT FLOATPLANE MUST NOT BE OFFERED ASPHALT, and only an
    /// amphibian may be offered both. Collapsing the last two into one `isSeaplane` flag would hand
    /// a float-only pilot a paved runway during an engine-out — a confident wrong answer on the one
    /// screen that exists for the worst minute of a flight.
    ///
    /// `nil` means land only, so every profile written before water operations existed keeps exactly
    /// the behaviour it has today rather than silently acquiring 561 seaplane bases.
    var waterOps: WaterOps?

    enum WaterOps: String, Codable, CaseIterable, Identifiable {
        case amphibian      // wheels plus floats or a hull — both surfaces
        case floatOnly      // straight floats or a flying boat — water only
        var id: String { rawValue }
        var title: String { self == .amphibian ? "Amphibian" : "Floats (water only)" }
    }

    /// THE TURN-BACK: the lowest height above the runway at which THIS pilot will consider turning back
    /// after an engine failure on takeoff, found by practising it at a safe height with an instructor
    /// (AC 61-83J, A.11.4). The app never computes, suggests or defaults it — a number derived from a
    /// glide model is too low exactly when the turn starts nose-high in a climb, and that is the
    /// accident the evidence ranks first. nil = not set, and the briefing says "land ahead".
    /// Optional with no default, like every field added after the first: a non-optional field would
    /// fail to decode older saved profiles, and `AircraftStore.load()` would set every one aside.
    var turnbackMinimumFtAGL: Int?
    /// The density altitude the pilot established that number in. The altitude a turn loses scales
    /// with weight over air density, so a number found at one density altitude is not valid at a
    /// higher one; the briefing puts today's beside it and never adjusts the number itself.
    var turnbackSetAtDensityAltitudeFt: Int?
    /// When they last practised it.
    var turnbackSetOn: Date?

    /// Engines and props, for the engine-sound listener (see `PowerplantSpec`). nil = not described,
    /// and the listener stays off for this aircraft: it cannot find the engine's lines without the
    /// cylinder and blade counts, and it never assumes them.
    var powerplant: PowerplantSpec?

    /// The mag check and the sound screen can be used on it: its engine is described, and turns a prop. A rotor is no prop.
    var canListenToEngine: Bool { powerplant?.isValid == true && isRotorcraft != true }

    /// The cruise speed to divide by, or nil when it is blank or zero (an older profile can hold 0).
    var usableCruiseKts: Double? { cruiseKts.flatMap { $0 > 0 ? Double($0) : nil } }

    /// Can this aircraft alight on water at all?
    var canLandOnWater: Bool { waterOps != nil }
    /// Can it use a conventional runway? Everything except a straight floatplane.
    var canLandOnLand: Bool { waterOps != .floatOnly }

    /// True when there's nothing worth keeping (drives add-sheet validation).
    var isEmpty: Bool { callsign.isEmpty && type.isEmpty }

    /// One-line label for the picker chip, e.g. "N8925T · Piper Seneca".
    var displayLine: String {
        let parts = [callsign, type].filter { !$0.isEmpty }
        return parts.isEmpty ? "Aircraft" : parts.joined(separator: " · ")
    }
}

/// UserDefaults-JSON persistence for the pilot's saved aircraft, mirroring `FlightPlan.load/save`.
/// Bounded (a hangar of 32 is plenty) so the stored blob can't grow without limit (rule 2).
enum AircraftStore {
    static let storageKey = "atc.aircraftProfiles"
    static let maxProfiles = 32

    /// Saved data this build could not read, one entry per record, kept exactly as it was stored.
    ///
    /// ⚠️ `save` REPLACES THE WHOLE LIST. One record from a newer version used to empty the hangar, and the
    /// next edit then wrote the short list over every other airplane. So whatever cannot be read is copied
    /// here before anything can be saved, and nothing here is ever dropped except by being read back.
    static let unreadableKey = "atc.aircraftProfiles.unreadable"
    static var unreadableCount: Int { unreadable().count }
    private static func unreadable() -> [Data] {
        UserDefaults.standard.array(forKey: unreadableKey) as? [Data] ?? []
    }

    /// The saved profiles that can be read (empty when nothing is stored). The rest, and any
    /// past the cap, go to `unreadableKey`, and any there that this build CAN read — after an update — come back.
    static func load() -> [AircraftProfile] {
        var profiles: [AircraftProfile] = []
        let before = unreadable()
        var kept = before
        for piece in pieces(UserDefaults.standard.data(forKey: storageKey)) {     // bounded by the stored list
            if profiles.count < maxProfiles,
               let p = try? JSONDecoder().decode(AircraftProfile.self, from: piece) {
                profiles.append(p)
            } else if !kept.contains(piece) {
                kept.append(piece)
            }
        }
        var still: [Data] = []
        var restored = false
        for piece in kept {                                                       // bounded by the stored list
            guard let p = try? JSONDecoder().decode(AircraftProfile.self, from: piece) else {
                still.append(piece); continue
            }
            if profiles.contains(where: { $0.id == p.id }) { continue }           // already in the list
            guard profiles.count < maxProfiles else { still.append(piece); continue }
            profiles.append(p)
            restored = true
        }
        // In this order, so that if the app stops between two writes a record exists twice, not never.
        if kept != before { UserDefaults.standard.set(kept, forKey: unreadableKey) }
        if restored { save(profiles) }
        if still != kept { UserDefaults.standard.set(still, forKey: unreadableKey) }
        return profiles
    }

    /// The stored list as one piece of JSON per record, or the whole of it when it is not a list.
    private static func pieces(_ data: Data?) -> [Data] {
        guard let data, !data.isEmpty else { return [] }
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [data] }
        // Sorted keys, so the same record gives the same bytes on every launch and is kept once.
        return list.map { item in
            (try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys, .fragmentsAllowed])) ?? data
        }
    }

    /// Persist `profiles` (empty list clears storage). Drops entries beyond the cap.
    static func save(_ profiles: [AircraftProfile]) {
        let kept = profiles.filter { !$0.isEmpty }.prefix(maxProfiles)
        guard !kept.isEmpty else { UserDefaults.standard.removeObject(forKey: storageKey); return }
        if let data = try? JSONEncoder().encode(Array(kept)) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: storageKey)
        UserDefaults.standard.removeObject(forKey: unreadableKey)
    }
}
