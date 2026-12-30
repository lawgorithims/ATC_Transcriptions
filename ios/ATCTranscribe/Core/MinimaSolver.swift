import Foundation

/// Turns the published table into THE NUMBER — the one altitude and the one visibility that apply to this
/// airplane, on this approach, in these conditions, right now.
///
/// This is the arithmetic a pilot otherwise does in the cockpit from three places at once: the minima
/// table for the category and the line being flown, the plate's notes for the temperature and altimeter
/// penalties, and the front matter of the chart book for the inoperative-components table. Each step is
/// small; doing all of them correctly while flying an approach is not, and the failure is silent.
///
/// EVERY STEP IS SHOWN. The solver never returns a bare figure — it returns the base value it started
/// from and the ordered list of adjustments it applied, so the result can be checked against the plate in
/// a couple of seconds. A number a pilot cannot verify is a number they should not use.
///
/// WHAT IT REFUSES TO COMPUTE. Where a plate carries an adjustment in prose that this cannot reduce to
/// arithmetic, it is surfaced VERBATIM as an advisory and the figure is left alone. Showing the sentence
/// and letting the pilot apply it is safe; guessing what it meant is not.
enum MinimaSolver {

    // MARK: request

    /// Components whose failure raises the visibility required. Named as the chart names them.
    enum InopComponent: String, CaseIterable, Identifiable, Equatable {
        case approachLights = "Approach lighting (ALSF/MALSR/SSALR)"
        case shortApproachLights = "Short approach lighting (MALSF/MALS/SSALF/SSALS/SALSF/SALS)"
        case odals = "ODALS"
        case touchdownZoneAndCenterline = "TDZL / RCLS"
        case rvrReadout = "RVR readout"
        var id: String { rawValue }
    }

    struct Request: Equatable {
        var category: PlateMinima.Category = .a
        var kind: PlateMinima.Kind = .ils
        /// Which row of that kind, when a plate publishes more than one. Boston's RNAV 4L prints two
        /// `LNAV/VNAV DA` lines — an ordinary one and a starred one with minima nearly a hundred feet
        /// lower — and showing only the first would hide a published line from the pilot entirely.
        var lineIndex: Int = 0
        /// Conditional blocks the pilot has answered YES to, by heading.
        var conditionals: Set<String> = []
        var inoperative: Set<InopComponent> = []
        /// True when the altimeter setting is not the local one — the plate's remote-altimeter penalty.
        var remoteAltimeter = false
        /// Outside air temperature at the field, °C. Drives the Baro-VNAV limit; nil when unknown, and an
        /// unknown temperature is reported as unknown rather than assumed to be inside the window.
        var temperatureC: Double?
    }

    // MARK: result

    struct Step: Equatable, Identifiable {
        let text: String
        /// Where the rule came from — the pilot has to be able to go and check it.
        let source: String
        var id: String { text + source }
    }

    struct Solution: Equatable {
        let label: String
        var kind: PlateMinima.Kind = .other
        let usesDecisionAltitude: Bool
        let altitudeFtMSL: Int?
        let visibility: PlateMinima.Visibility?
        let base: PlateMinima.Value
        let steps: [Step]
        /// Set when the line may not be flown at all in the stated conditions.
        let notAuthorised: String?
        /// Prose from the plate that changes the answer but was not reduced to arithmetic.
        let advisories: [String]
        var needsApproval = false
        /// The line carries a `*` or `#`, so its figure holds only under the note the mark points to.
        var isMarked = false

        /// The line may be flown, but the plate's own words have to supply this figure.
        var needsPlateForAltitude: Bool { notAuthorised == nil && altitudeFtMSL == nil }
        var needsPlateForVisibility: Bool { notAuthorised == nil && visibility == nil }
        /// Height above touchdown or airport for the altitude SHOWN: a remote-altimeter increase raises both.
        var heightAboveFt: Int? {
            guard let shown = altitudeFtMSL, let published = base.altitudeFtMSL,
                  let height = base.heightAboveFt else { return nil }
            return height + (shown - published)
        }

        var isUsable: Bool { notAuthorised == nil && altitudeFtMSL != nil }
        /// `DA` or `MDA` — not interchangeable, and the label is half the meaning of the number.
        var altitudeKind: String { usesDecisionAltitude ? "DA" : "MDA" }
    }

    // MARK: solve

    static func solve(_ minima: PlateMinima, request: Request) -> Solution? {
        guard let row = row(in: minima, kind: request.kind, lineIndex: request.lineIndex,
                            conditionals: request.conditionals),
              let base = row.values[request.category] else { return nil }
        assert(!row.label.isEmpty, "MinimaSolver: unlabelled row")

        var steps: [Step] = []
        var advisories: [String] = []
        var altitude = base.altitudeFtMSL
        var visibility = base.visibility
        var notAuthorised: String? = base.isNA ? "Published NA for Category \(request.category.rawValue)." : nil

        // A digit lost in reading the table (`886` read as `86`) shows up here, and nowhere else.
        if !agreesOnTouchdownElevation(base, kind: request.kind, in: minima) {
            altitude = nil
            visibility = nil
            advisories.append("This line may be misread: its altitude and height do not agree with the rest of the table. Use the plate.")
        }

        // The block that was asked for has to settle this line by itself. Falling back to the main table, or picking
        // one of two blocks, could give the lower figure.
        if let doubt = conditionalDoubt(minima, request: request) {
            altitude = nil
            visibility = nil
            advisories.append(doubt)
        }
        if row.isMarked {
            advisories.append("This line is marked \(row.name.dropFirst(row.label.count).trimmingCharacters(in: .whitespaces)) on the plate. Read that note before you use it.")
        }
        if needsApproval(row) { advisories.append("Special authorization required for this line.") }

        // Conditional blocks that were answered yes and DID supply a replacement row.
        for c in minima.conditionals.prefix(8) where request.conditionals.contains(c.heading) {
            if c.rows.contains(where: { $0.kind == request.kind }) {
                steps.append(Step(text: "Using the minima published for: \(c.question.dropLast())",
                                  source: "This plate"))
            }
        }

        // Temperature limit on Baro-VNAV. This one can forbid the line outright.
        if request.kind == .baroVNAV, let limit = temperatureLimit(minima) {
            switch temperatureVerdict(limit, temperatureC: request.temperatureC) {
            case .outside(let why): notAuthorised = notAuthorised ?? why
            case .unknown(let why): advisories.append(why)
            case .inside: break
            }
        }
        if request.kind == .baroVNAV, usesOtherAltimeter(minima, request: request) || !asksAboutAltimeter(minima),
           let limit = minima.notes.first(where: PlateNoteParser.isBaroVNAVLimit) {
            advisories.append(limit.text)
        }

        var w = Working(altitude: altitude, visibility: visibility, notAuthorised: notAuthorised,
                        steps: steps, advisories: advisories)
        if request.remoteAltimeter { applyAltimeter(to: &w, minima, request: request, base: base) }
        if !request.inoperative.isEmpty { applyInoperative(to: &w, minima, request: request) }

        for note in minima.notes.prefix(PlateNoteParser.maxNotes)  // bounded (rule 2)
        where note.effect == .conditionalLimit && ConditionalLimit.concerns(note.text, request.kind) {
            w.advisories.append(note.text)
        }
        // Night restrictions and anything else the plate flags for this line.
        for note in minima.notes.prefix(PlateNoteParser.maxNotes) {        // bounded (rule 2)
            if case .nightRestriction(let text) = note.effect, applies(text, to: request.kind) {
                w.advisories.append(text)
            }
        }

        return Solution(label: row.name,
                        kind: row.kind,
                        usesDecisionAltitude: request.kind.usesDecisionAltitude,
                        altitudeFtMSL: w.notAuthorised == nil ? w.altitude : nil,
                        visibility: w.notAuthorised == nil ? w.visibility : nil,
                        base: base,
                        steps: w.steps,
                        notAuthorised: w.notAuthorised,
                        advisories: PlateMinimaParser.unique(w.advisories),
                        needsApproval: needsApproval(row),
                        isMarked: row.isMarked)
    }

    /// The answer while the corrections are being applied.
    private struct Working {
        var altitude: Int?
        var visibility: PlateMinima.Visibility?
        var notAuthorised: String?
        var steps: [Step]
        var advisories: [String]
    }

    /// Remote altimeter setting: a published increase, for the lines its note names.
    private static func applyAltimeter(to w: inout Working, _ minima: PlateMinima, request: Request,
                                       base: PlateMinima.Value) {
        let change = altimeterChange(minima, request: request, base: base)
        w.notAuthorised = w.notAuthorised ?? change.notAuthorised
        if let feet = change.addFt, let a = w.altitude {
            w.altitude = a + feet
            w.steps.append(Step(text: change.text, source: change.source))
        }
        if change.altitudeUnread { w.altitude = nil }
        if change.visibilityUnread { w.visibility = nil }
        w.advisories += change.advisories
    }

    /// Inoperative components raise the visibility, never the altitude.
    private static func applyInoperative(to w: inout Working, _ minima: PlateMinima, request: Request) {
        guard w.visibility != nil else { return }
        if let note = inoperativeNote(minima, request: request) {
            w.visibility = nil
            w.advisories.append("This plate has its own note for inoperative components. Use the plate for visibility: \(note)")
            return
        }
        let outcome = InopTable.apply(inoperative: request.inoperative, kind: request.kind,
                                      category: request.category, visibility: w.visibility)
        if let v = outcome.visibility, v != w.visibility {
            w.steps.append(Step(text: "\(outcome.reason): visibility \(v.label)", source: InopTable.source))
        }
        w.visibility = outcome.visibility
        if let r = outcome.uncomputed { w.advisories.append(r) }
    }

    /// Altitude minus height above touchdown is the touchdown elevation, the same for every straight-in line on
    /// the plate. A value that disagrees with at least as many lines as agree with it is not shown.
    static func agreesOnTouchdownElevation(_ v: PlateMinima.Value, kind: PlateMinima.Kind, in minima: PlateMinima) -> Bool {
        func elevation(_ v: PlateMinima.Value) -> Int? {
            guard let a = v.altitudeFtMSL, let h = v.heightAboveFt else { return nil }
            return a - h
        }
        guard let mine = elevation(v) else { return true }
        guard mine > -300 else { return false }                   // no US airport is that far below sea level
        guard kind != .circling, kind != .sidestep else { return true }
        var same = 0, other = 0
        for row in minima.rows.prefix(32) where row.kind != .circling && row.kind != .sidestep {   // bounded (rule 2)
            let elevations = row.values.values.compactMap(elevation)
            guard !elevations.isEmpty else { continue }
            if elevations.contains(where: { abs($0 - mine) <= 5 }) { same += 1 } else { other += 1 }
        }
        return other == 0 || same > other
    }

    /// Why the conditional blocks switched on do not settle this line, or nil when they do.
    static func conditionalDoubt(_ minima: PlateMinima, request: Request) -> String? {
        let engaged = minima.conditionals.prefix(8).filter { request.conditionals.contains($0.heading) }   // bounded (rule 2)
        let supplying = engaged.filter { c in c.rows.contains { $0.kind == request.kind } }
        if supplying.count > 1 { return "More than one set of minimums covers this line. Use the plate." }
        guard supplying.isEmpty else { return nil }
        if engaged.contains(where: \.isIncomplete) {
            return "The minimums for that condition could not all be read. Use the plate."
        }
        // A set for another altimeter setting replaces the whole table. The main figure is for the local setting.
        guard usesOtherAltimeter(minima, request: request) else { return nil }
        return "The plate gives no figure for this line with that altimeter setting. Use the plate."
    }

    /// Is a set of minimums for another altimeter setting switched on?
    private static func usesOtherAltimeter(_ minima: PlateMinima, request: Request) -> Bool {
        minima.conditionals.prefix(8).contains {                  // bounded (rule 2)
            request.conditionals.contains($0.heading) && $0.heading.uppercased().contains("ALTIMETER")
        }
    }

    /// Does the panel ask which altimeter setting is in use? Without that question a limit that depends on the setting
    /// has to be shown always. A plate can say `Use SMF altimeter setting` and nothing about a local one.
    private static func asksAboutAltimeter(_ minima: PlateMinima) -> Bool {
        altimeterNote(minima) != nil
            || minima.conditionals.prefix(8).contains { $0.heading.uppercased().contains("ALTIMETER") }      // bounded (rule 2)
    }

    /// Category II, III and special Category I lines, and every RNP AR line, need approval beyond the rating.
    static func needsApproval(_ row: PlateMinima.Row) -> Bool {
        if row.kind == .rnpAR { return true }
        guard row.kind == .ils else { return false }
        let u = row.label.uppercased()
        return u.contains("CAT") || u.hasSuffix("RA") || row.values.values.contains { isBelow($0) }
    }
    private static func isBelow(_ v: PlateMinima.Value) -> Bool { InopTable.isBelowCategoryI(.ils, v.visibility) }

    /// The lines open to anyone: a line with a note mark or a special approval is left out when the same kind has one
    /// without. Its lower figure depends on something the app does not know, such as a climb gradient.
    static func unrestrictedLines(_ minima: PlateMinima) -> [(kind: PlateMinima.Kind, index: Int)] {
        func isPlain(_ r: PlateMinima.Row) -> Bool { !r.isMarked && (r.kind == .rnpAR || !needsApproval(r)) }
        return availableLines(minima).filter { line in
            let same = minima.rows.filter { $0.kind == line.kind }
            guard line.index < same.count, same.contains(where: isPlain) else { return true }
            return isPlain(same[line.index])
        }
    }

    /// The one line the approach brief quotes: the first kind the approach is flown to, and of that kind the highest
    /// figure open to anyone. The brief has no room for a condition, so it never quotes the lower line that needs one.
    static func briefLine(_ minima: PlateMinima,
                          applies: (PlateMinima.Kind) -> Bool) -> (category: PlateMinima.Category, solution: Solution)? {
        guard let kind = minima.rows.first(where: { applies($0.kind) })?.kind else { return nil }
        let rows = minima.rows.filter { $0.kind == kind }
        guard let category = PlateMinima.Category.allCases.first(where: { c in rows.contains { $0.values[c]?.altitudeFtMSL != nil } })
        else { return nil }
        let shown = unrestrictedLines(minima).filter { $0.kind == kind }.prefix(16)      // bounded (rule 2)
            .compactMap { solve(minima, request: Request(category: category, kind: kind, lineIndex: $0.index)) }
            .filter(\.isUsable)
        guard let highest = shown.max(by: { ($0.altitudeFtMSL ?? 0) < ($1.altitudeFtMSL ?? 0) }) else { return nil }
        return (category, highest)
    }

    /// Shown beside a figure when `mayBeHigher` is true.
    static let mayBeHigherText = "can be higher, see plate"

    /// May the plate print a higher figure for the line quoted? A marked line is quoted only when none without a
    /// mark was read. If anything on the plate could not be read, the higher line may be what is missing.
    static func mayBeHigher(_ line: Solution, category: PlateMinima.Category,
                            in result: PlateMinimaParser.Result) -> Bool {
        guard let minima = result.minima, let altitude = line.altitudeFtMSL else { return false }
        if line.isMarked, !result.refusals.isEmpty { return true }
        return hasHigherConditionalLine(minima, kind: line.kind, category: category, than: altitude)
    }

    /// Does the plate print a higher figure for this kind under a condition, such as another altimeter setting?
    static func hasHigherConditionalLine(_ minima: PlateMinima, kind: PlateMinima.Kind,
                                         category: PlateMinima.Category, than altitude: Int) -> Bool {
        minima.conditionals.prefix(8).contains { c in                                     // bounded (rule 2)
            c.isIncomplete || c.rows.contains { $0.kind == kind && ($0.values[category]?.altitudeFtMSL ?? 0) > altitude }
        }
    }

    /// The row to read: a conditional block's version when its condition is engaged, otherwise the base.
    static func row(in minima: PlateMinima, kind: PlateMinima.Kind, lineIndex: Int = 0,
                    conditionals: Set<String>) -> PlateMinima.Row? {
        for c in minima.conditionals.prefix(8) where conditionals.contains(c.heading) {
            let matches = c.rows.filter { $0.kind == kind }
            let base = minima.rows.filter { $0.kind == kind }
            let name = lineIndex < base.count ? base[lineIndex].name : nil
            if let same = matches.first(where: { $0.name == name }) { return same }
            if !matches.isEmpty { return matches[min(lineIndex, matches.count - 1)] }
        }
        let matches = minima.rows.filter { $0.kind == kind }
        guard !matches.isEmpty else { return nil }
        return matches[min(lineIndex, matches.count - 1)]
    }

    /// Every line the plate publishes, in printed order, as (kind, index-within-kind).
    static func availableLines(_ minima: PlateMinima) -> [(kind: PlateMinima.Kind, index: Int)] {
        var counts: [PlateMinima.Kind: Int] = [:]
        var out: [(PlateMinima.Kind, Int)] = []
        for r in minima.rows.prefix(32) {                         // bounded (rule 2)
            let i = counts[r.kind, default: 0]
            out.append((r.kind, i))
            counts[r.kind] = i + 1
        }
        return out
    }

    // MARK: notes

    /// The plate's remote-altimeter note, when it publishes one.
    static func altimeterNote(_ minima: PlateMinima) -> (text: String, rule: AltimeterRule)? {
        for n in minima.notes.prefix(PlateNoteParser.maxNotes) {        // bounded (rule 2)
            switch n.effect {
            case .altimeterPenalty: break
            case .advisory where !PlateNoteParser.isInoperativeNote(n) && !PlateNoteParser.isBaroVNAVLimit(n): break
            default: continue
            }
            if let rule = AltimeterRule(n.text) { return (n.text, rule) }
        }
        return nil
    }

    struct AltimeterChange: Equatable {
        var addFt: Int?
        var text = ""
        var source = ""
        var altitudeUnread = false
        var visibilityUnread = false
        var notAuthorised: String?
        var advisories: [String] = []
    }

    /// What the note does to the line being flown. A figure the note does not plainly give for this line is
    /// reported as unread: the pilot reads it on the plate, and no number is shown.
    static func altimeterChange(_ minima: PlateMinima, request: Request, base: PlateMinima.Value) -> AltimeterChange {
        var out = AltimeterChange()
        guard let note = altimeterNote(minima), !base.isNA else { return out }
        if note.rule.procedureNA {
            out.notAuthorised = "Procedure NA without this altimeter setting."
            out.advisories = [note.text]
            return out
        }
        out.source = note.rule.source.isEmpty ? "This plate" : "\(note.rule.source) altimeter setting"
        out.visibilityUnread = note.rule.mayRaiseVisibility(of: request.kind)
        if let feet = altimeterIncrease(minima, rule: note.rule, request: request, base: base) {
            out.addFt = feet
            out.text = "Not using the local altimeter setting: +\(feet) ft"
        } else {
            out.altitudeUnread = true
        }
        if out.altitudeUnread || out.visibilityUnread {
            let what = out.altitudeUnread ? (out.visibilityUnread ? "altitude and visibility" : "altitude") : "visibility"
            out.advisories.append("Use the plate for \(what): \(note.text)")
        }
        if request.kind == .baroVNAV,
           let limit = minima.notes.first(where: PlateNoteParser.isBaroVNAVLimit) {
            out.advisories.append(limit.text)
        }
        return out
    }

    /// The increase in feet for this line, or nil when the note does not settle it.
    private static func altimeterIncrease(_ minima: PlateMinima, rule: AltimeterRule, request: Request,
                                          base: PlateMinima.Value) -> Int? {
        guard let published = base.altitudeFtMSL, !InopTable.isBelowCategoryI(request.kind, base.visibility),
              case .change(let amount) = rule.altitude(for: request.kind),
              let feet = increase(amount, published: published, minima, rule: rule, request: request) else { return nil }
        return agreesWithOtherIncreases(feet, minima, rule: rule, kind: request.kind) ? feet : nil
    }

    /// How far a DA increase and an MDA increase in one note can lie apart. Both come from the distance to the other
    /// airport, and the MDA one is rounded up.
    static let increaseSpreadFt = 60
    /// With nothing to compare it with, an increase this large is not taken on trust.
    static let largestLoneIncreaseFt = 400

    /// A digit of a small fraction can end up joined to the figure after it, so `all MDAs 60 feet` reads as 460. The
    /// other half of the note shows it: the DA goes up by nearly the same amount.
    private static func agreesWithOtherIncreases(_ feet: Int, _ minima: PlateMinima, rule: AltimeterRule,
                                                 kind: PlateMinima.Kind) -> Bool {
        var others: [Int] = []
        for row in minima.rows.prefix(32) where row.kind.usesDecisionAltitude != kind.usesDecisionAltitude {   // bounded (rule 2)
            guard case .change(let amount) = rule.altitude(for: row.kind) else { continue }
            switch amount {
            case .add(let f): others.append(f)
            case .to(let altitude): others += row.values.values.compactMap(\.altitudeFtMSL).map { altitude - $0 }.filter { $0 > 0 }
            }
        }
        guard !others.isEmpty else { return feet < largestLoneIncreaseFt }
        return others.contains { abs($0 - feet) <= increaseSpreadFt }
    }

    private static func increase(_ amount: AltimeterRule.Amount, published: Int, _ minima: PlateMinima,
                                 rule: AltimeterRule, request: Request) -> Int? {
        switch amount {
        case .add(let feet):
            return feet
        case .to(let altitude):
            // `DA to 1473 feet` replaces one published figure, so it must have only one line it can mean.
            let lines = minima.rows.prefix(32).filter { $0.kind == request.kind }
            let swapped = minima.conditionals.prefix(8).contains { c in
                request.conditionals.contains(c.heading) && c.rows.contains { $0.kind == request.kind }
            }
            let unnamed = rule.changes.contains { $0.covers(request.kind) && $0.lines.isEmpty }
            let sameSort = Set(minima.rows.prefix(32).filter { $0.kind.usesDecisionAltitude == request.kind.usesDecisionAltitude }
                .map(\.kind.shortLabel))
            guard lines.count == 1, !swapped, !unnamed || sameSort.count == 1,
                  Set(lines[0].values.values.compactMap(\.altitudeFtMSL)).count == 1,
                  altitude > published, altitude - published <= 1_000 else { return nil }
            return altitude - published
        }
    }

    /// The plate's own note on inoperative components, when it could concern this line. The FAA table is
    /// `to be used unless amended by notes on the approach chart`.
    static func inoperativeNote(_ minima: PlateMinima, request: Request) -> String? {
        guard !request.inoperative.subtracting([.rvrReadout]).isEmpty else { return nil }
        for n in minima.notes.prefix(PlateNoteParser.maxNotes) where PlateNoteParser.isInoperativeNote(n) {    // bounded (rule 2)
            if PlateNoteParser.inoperativeNote(n.text, mayConcern: request.kind) { return n.text }
        }
        return nil
    }

    static func temperatureLimit(_ minima: PlateMinima) -> (minC: Int?, maxC: Int?)? {
        for n in minima.notes.prefix(PlateNoteParser.maxNotes) {        // bounded (rule 2)
            if case .baroVNAVTemperatureLimit(let lo, let hi) = n.effect { return (lo, hi) }
        }
        return nil
    }

    enum TemperatureVerdict: Equatable { case inside, outside(String), unknown(String) }

    /// Is the Baro-VNAV line authorised at this temperature?
    ///
    /// The limit is on the AIRCRAFT's uncompensated barometric vertical guidance, not on the procedure: in
    /// cold air the true height of a barometric path sits below the indicated one, and the error grows
    /// toward the ground. Outside the published window the line is not available, and an unknown
    /// temperature is reported as unknown — never quietly treated as inside.
    static func temperatureVerdict(_ limit: (minC: Int?, maxC: Int?), temperatureC: Double?) -> TemperatureVerdict {
        guard let t = temperatureC else {
            let lo = limit.minC.map { "\($0)°C" } ?? "the published limit"
            return .unknown("LNAV/VNAV is NA below \(lo) for uncompensated Baro-VNAV — field temperature unknown.")
        }
        if let lo = limit.minC, t < Double(lo) {
            return .outside("LNAV/VNAV NA: \(Int(t.rounded()))°C is below the published \(lo)°C limit for uncompensated Baro-VNAV.")
        }
        if let hi = limit.maxC, t > Double(hi) {
            return .outside("LNAV/VNAV NA: \(Int(t.rounded()))°C is above the published \(hi)°C limit for uncompensated Baro-VNAV.")
        }
        return .inside
    }

    /// Does a `… NA at night` restriction bear on the line being flown?
    static func applies(_ text: String, to kind: PlateMinima.Kind) -> Bool {
        let u = text.uppercased()
        if u.hasPrefix("PROCEDURE") { return true }
        if u.hasPrefix("CIRCLING") { return kind == .circling }
        if u.hasPrefix("STRAIGHT-IN") { return kind != .circling }
        return true
    }
}

/// The FAA's INOPERATIVE COMPONENTS OR VISUAL AIDS TABLE, from the front matter of every Terminal
/// Procedures volume (page dated 25051, checked in cycles 2609 to 2701).
///
/// It raises the VISIBILITY required when a component of the approach lighting or the runway's touchdown
/// aids has failed; it never changes the altitude. Its five sections, as printed:
///
///   (1) ILS, PAR, LPV, GLS                 all ALS types except ODALS          +¼ mile
///   (2) the same at RVR 1800/2000/2200     ALSF, MALSR, SSALR                  to RVR 4000/4500/4500
///                                          TDZL or RCLS                        to RVR 2400
///                                          RVR                                 to ½ mile
///   (3) every other line                   ALSF, MALSR, SSALR                  +½ mile
///                                          MALSF, MALS, SSALF, SSALS, SALSF, SALS  +¼ mile
///   (4) sidestep, Categories C and D       ALSF, MALSR, SSALR (sidestep runway)  +½ mile
///   (5) all lines                          ODALS                               +¼ mile A-B, +⅛ mile C-D
///
/// It covers Categories A to D, not E, and not circling. Notes on the plate override it. Where it does not
/// answer, `uncomputed` says so and no visibility is returned.
enum InopTable {

    static let source = "Inoperative Components or Visual Aids Table, TPP front matter"

    struct Outcome {
        var visibility: PlateMinima.Visibility?
        var reason: String = ""
        var uncomputed: String?
    }

    static func apply(inoperative: Set<MinimaSolver.InopComponent>,
                      kind: PlateMinima.Kind,
                      category: PlateMinima.Category,
                      visibility: PlateMinima.Visibility?) -> Outcome {
        guard let vis = visibility, !inoperative.isEmpty else { return Outcome(visibility: visibility) }
        guard kind != .circling else {
            return Outcome(visibility: vis, uncomputed: "The inoperative-components table does not apply to circling minimums.")
        }
        guard category != .e else { return unread("The inoperative-components table does not cover Category E.") }
        guard kind != .other, !isBelowCategoryI(kind, vis) else {
            return unread("The inoperative-components table does not cover this line.")
        }

        // Several failures do not add up: `each minimum is raised to the highest minimum required by any
        // single component`.
        var out = vis
        var reasons: [String] = []
        for part in MinimaSolver.InopComponent.allCases where part != .rvrReadout && inoperative.contains(part) {
            switch minimum(with: part, kind: kind, category: category, published: vis) {
            case .unknown:
                return unread("The inoperative-components table does not settle this line.")
            case .none: continue
            case .raised(let v, let why):
                reasons.append(why)
                if v > out { out = v }
            }
        }
        if inoperative.contains(.rvrReadout), case .rvrFt = out {
            // RVR cannot be reported: the comparable statute-mile figure is flown instead.
            guard let miles = statuteEquivalent(out) else {
                return unread("The FAA's RVR table does not convert this value.")
            }
            out = miles
            reasons.append("RVR inoperative")
        }
        return Outcome(visibility: out, reason: reasons.isEmpty ? "Inoperative components" : reasons.joined(separator: ", "))
    }

    private static func unread(_ why: String) -> Outcome {
        Outcome(visibility: nil, uncomputed: why + " Use the plate for visibility.")
    }

    private enum Minimum { case none, unknown, raised(PlateMinima.Visibility, String) }

    /// One component's row of the table for one line.
    private static func minimum(with part: MinimaSolver.InopComponent, kind: PlateMinima.Kind,
                                category: PlateMinima.Category, published: PlateMinima.Visibility) -> Minimum {
        let precision = kind == .ils || kind == .lpv || kind == .gls
        var lowRVR: Int?
        if precision, case .rvrFt(let f) = published, f < 2_400 { lowRVR = f }
        func add(_ sixteenths: Int, _ why: String) -> Minimum {
            guard let now = Self.sixteenths(of: published) else { return .unknown }
            return .raised(.statuteSixteenths(now + sixteenths), why)
        }
        switch part {
        case .odals:
            return add(category == .a || category == .b ? 4 : 2, "ODALS inoperative")
        case .touchdownZoneAndCenterline:
            return lowRVR == nil ? .none : .raised(.rvrFt(2_400), "TDZL/RCLS inoperative")
        case .approachLights, .shortApproachLights:
            let why = part == .approachLights ? "Approach lighting inoperative" : "Short approach lighting inoperative"
            // Section (2) names only the long systems. The short ones take the same figure here, which is
            // never lower than section (1) would give.
            if let f = lowRVR { return .raised(.rvrFt(f <= 1_800 ? 4_000 : 4_500), why) }
            if precision { return add(4, why) }
            if kind == .sidestep {
                guard part == .approachLights, category == .c || category == .d else { return .unknown }
                return add(8, "Approach lighting to the sidestep runway inoperative")
            }
            return add(part == .approachLights ? 8 : 4, why)
        case .rvrReadout:
            return .none
        }
    }

    /// Category II and III lines, below RVR 1800. The table has no section for them.
    static func isBelowCategoryI(_ kind: PlateMinima.Kind, _ v: PlateMinima.Visibility?) -> Bool {
        guard kind == .ils || kind == .lpv || kind == .gls, case .rvrFt(let f)? = v else { return false }
        return f < 1_800
    }

    /// The front matter's comparable values of RVR and visibility. A value between two rows takes the next
    /// higher RVR; the table ends at RVR 6000.
    static func statuteEquivalent(_ v: PlateMinima.Visibility) -> PlateMinima.Visibility? {
        guard case .rvrFt(let f) = v else { return v }
        switch f {
        case ...1_600: return .statuteSixteenths(4)               // ¼
        case ...2_600: return .statuteSixteenths(8)               // ½
        case ...3_500: return .statuteSixteenths(10)              // ⅝
        case ...4_000: return .statuteSixteenths(12)              // ¾
        case ...4_500: return .statuteSixteenths(14)              // ⅞
        case ...5_500: return .statuteSixteenths(16)              // 1
        case ...6_000: return .statuteSixteenths(20)              // 1¼
        default:       return nil
        }
    }

    static func sixteenths(of v: PlateMinima.Visibility) -> Int? {
        guard case .statuteSixteenths(let s)? = statuteEquivalent(v) else { return nil }
        return s
    }
}
