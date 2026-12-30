import Foundation

/// Reads the plate's NOTES for the things that change the numbers.
///
/// Three of the adjustments a pilot has to apply by hand are printed as prose in the notes box, not as
/// rows in the table: the penalty for a remote altimeter setting, the temperature window outside which
/// Baro-VNAV is not authorised, and the night restrictions. All three are PARSED rather than assumed —
/// the temperature limit in particular is computed per procedure by the FAA and differs plate to plate,
/// so a hardcoded −15 °C would be quietly wrong wherever the chart says otherwise.
///
/// Notes wrap freely across the box, so matching runs over the page's text joined into one string. That
/// is safe here because each pattern is anchored on a long, specific phrase the FAA uses verbatim.
enum PlateNoteParser {

    /// Cap on rows joined for note matching (rule 2).
    static let maxRows = 400

    static func notes(words: [PlateWord]) -> [PlateNote] {
        let rows = PlateText.rows(words, tolerance: PlateMinimaParser.rowTolerance)
        var joined = ""
        for row in rows.prefix(maxRows) { joined += PlateText.line(row) + " " }   // bounded (rule 2)
        return notes(inText: joined)
    }

    /// Pure over the joined page text — the unit under test.
    static func notes(inText raw: String) -> [PlateNote] {
        let text = withSpacesPutBack(raw)
            .replacingOccurrences(of: "\u{2010}", with: "-")
            .replacingOccurrences(of: "\u{2013}", with: "-")
            .replacingOccurrences(of: "\u{2212}", with: "-")      // MINUS SIGN — the FAA typesets −15°C with it
            .replacingOccurrences(of: "  ", with: " ")
        var out: [PlateNote] = []
        if let n = altimeterPenalty(text) { out.append(n) }
        if let n = inoperativeNote(text) { out.append(n) }
        if let n = baroVNAVAltimeterLimit(text) { out.append(n) }
        if let n = baroVNAVTemperature(text) { out.append(n) }
        out.append(contentsOf: nightRestrictions(text))
        return out
    }

    /// iOS 27 can leave out the space between two words of a note, most often after a digit: `4increase all MDAs 60
    /// feet`, `1 8LPV all Cats visibility`. A line named that way would go unseen, and with it what the note does to it.
    static func withSpacesPutBack(_ raw: String) -> String {
        let word = "LPV|LNAV|LP|GLS|Cats?|Circling|S-|all|and|visibilit|DAs?|MDAs?|feet|increase|SM|miles?"
        let joints = [#"(\d)("# + word + ")",
                      #"\b(increase|visibility|feet|and|all|received|DAs?|MDAs?|Cats|below|above|to)([-\x{2010}\x{2013}\x{2212}]?\d)"#,
                      #"([a-z]{2})([A-Z]{2}|Circling|Baro-VNAV|Cats? )"#]
        return joints.reduce(raw) { $0.replacingOccurrences(of: $1, with: "$1 $2", options: .regularExpression) }
    }

    // MARK: notes that are printed and were not read

    /// The page's text can come back with another box read into the middle of a note, or with its spaces gone, and the
    /// note then matches nothing. The words that open it are still there, and what it says is not known: that is told.
    static func unread(inText raw: String, notes: [PlateNote], hasBaroVNAV: Bool) -> [String] {
        let flat = raw.filter { !$0.isWhitespace }.lowercased()
        var out: [String] = []
        if hasBaroVNAV, flat.contains("uncompensated"), !readsWholeTemperatureLimit(notes, in: raw) {
            out.append("The temperature limits for LNAV/VNAV could not all be read. Use the plate.")
        }
        let altimeterRead = notes.contains { !isInoperativeNote($0) && !isBaroVNAVLimit($0) && AltimeterRule($0.text) != nil }
        if flat.contains("settingnotreceived"), !altimeterRead {
            out.append("The note for when the local altimeter setting is not received could not be read. Use the plate.")
        }
        return out
    }

    /// Both ends were read, or the sentence stops after the first one.
    private static func readsWholeTemperatureLimit(_ notes: [PlateNote], in text: String) -> Bool {
        for n in notes.prefix(12) {                               // bounded (rule 2)
            guard case .baroVNAVTemperatureLimit(_, let maxC) = n.effect else { continue }
            if maxC != nil { return true }
            let stop = NSRegularExpression.escapedPattern(for: n.text) + #"\s*(?:\(\s*[-\x{2010}\x{2013}\x{2212}]?\d{1,3}\s*°?\s*F\s*\))?\s*\."#
            return firstMatch(stop, in: text.replacingOccurrences(of: "\u{2212}", with: "-")
                .replacingOccurrences(of: "\u{2010}", with: "-").replacingOccurrences(of: "\u{2013}", with: "-")
                .replacingOccurrences(of: "  ", with: " ")) != nil
        }
        return false
    }

    // MARK: altimeter

    /// `When local altimeter setting not received, use Providence altimeter setting and increase all
    /// MDA 80 feet.` The solver re-reads `text` with `AltimeterRule`, because one figure cannot carry the
    /// separate DA and MDA increases most plates print. A note the rule cannot reduce to a plain increase is
    /// kept as an advisory, so the panel can ask for it and then say to use the plate.
    static func altimeterPenalty(_ text: String) -> PlateNote? {
        guard let sentence = AltimeterRule.excerpt(text), let rule = AltimeterRule(sentence) else { return nil }
        let adds = rule.changes.compactMap { change -> Int? in
            if case .add(let feet) = change.amount { return feet } else { return nil }
        }
        guard let largest = adds.max(), adds.count == rule.changes.count else {
            return PlateNote(text: sentence, effect: .advisory)
        }
        return PlateNote(text: sentence, effect: .altimeterPenalty(addFt: largest, source: rule.source))
    }

    // MARK: inoperative components

    /// The plate's own words about inoperative lights. The FAA table yields to them, and their fractions do
    /// not survive text extraction, so they are shown, never computed. `VGSI inop` is about night circling.
    static func inoperativeNote(_ text: String) -> PlateNote? {
        guard let at = text.range(of: inoperativePattern, options: .regularExpression) else { return nil }
        return PlateNote(text: MinimaNoteText.excerpt(text, from: at.lowerBound), effect: .advisory)
    }

    static func isInoperativeNote(_ note: PlateNote) -> Bool {
        note.effect == .advisory
            && note.text.range(of: inoperativePattern, options: .regularExpression)?.lowerBound == note.text.startIndex
    }
    static func isBaroVNAVLimit(_ note: PlateNote) -> Bool { note.effect == .advisory && note.text.hasPrefix("Baro") }

    static let inoperativePattern = #"(?i)(?:\b(?:for|when)\s+)?(?:\b(?:ALS|ALSF(?:-\d)?|SSALR|MALSR|MALSF|MALS|SSALF|SSALS|SALS|ODALS|TDZL|RCLS|TDZ/CL|HIRL|RVR|approach\s+lights?)\s+)?(?<!VGSI\s)(?<!PAPI\s)(?<!VASI\s)\binop"#

    /// Could this inoperative note concern `kind`? Only a sentence that names other lines, and not this one,
    /// says no. A sentence that names none is taken to mean every line.
    ///
    /// The excerpt runs on into the notes that follow, so the inoperative sentence is judged on its own first.
    /// `For inop ALS, increase Cat C visibility to 2 SM. Circling NA south of Rwy 6.` is about every line.
    static func inoperativeNote(_ text: String, mayConcern kind: PlateMinima.Kind) -> Bool {
        let parts = MinimaNoteText.split(text, on: #"(?i)\binop"#)
        for part in parts.dropFirst().prefix(12) {                // bounded (rule 2)
            let sentence = MinimaNoteText.split(part, on: #"\.\s|;"#).first ?? part
            if MinimaNoteText.lines(in: sentence).isEmpty { return true }
            let named = MinimaNoteText.lines(in: part)
            if named.contains(where: { $0.covers(kind) }) { return true }
        }
        return parts.count < 2
    }

    /// `Baro-VNAV and VDP NA when using Platteville altimeter setting.`
    static func baroVNAVAltimeterLimit(_ text: String) -> PlateNote? {
        let pattern = #"(?i)Baro-?VNAV(?:\s+and\s+VDP)?\s+NA\s+(?:when\s+using|with)\s+[^.;:]{2,80}?altimeter\s+setting"#
        guard let m = firstMatch(pattern, in: text), let sentence = m.first else { return nil }
        return PlateNote(text: sentence + ".", effect: .advisory)
    }

    // MARK: Baro-VNAV temperature window

    /// `For uncompensated Baro-VNAV systems, LNAV/VNAV NA below -15°C (5°F) or above 47°C (117°F).`
    ///
    /// This is item 24. The limit is a real airworthiness restriction on the *aircraft's* uncompensated
    /// Baro-VNAV, not on the procedure, and it exists because a cold day makes the true altitude of a
    /// barometric path lower than the indicated one — exactly the direction that matters near the ground.
    static func baroVNAVTemperature(_ text: String) -> PlateNote? {
        let pattern = #"(?i)(?:uncompensated\s+)?Baro-?VNAV[^.]{0,80}?NA\s+below\s*(-?\d{1,2})\s*°?\s*C(?:[^.]{0,60}?above\s*(\d{1,2})\s*°?\s*C)?"#
        if let m = firstMatch(pattern, in: text), m.count >= 2, let lo = Int(m[1]) {
            let hi = m.count >= 3 ? Int(m[2]) : nil
            return PlateNote(text: m[0].trimmingCharacters(in: .whitespaces),
                             effect: .baroVNAVTemperatureLimit(minC: lo, maxC: hi))
        }
        // Some plates word it the other way round: "LNAV/VNAV NA below -20°C (-4°F)."
        let alt = #"(?i)LNAV/\s?VNAV\s+NA\s+below\s*(-?\d{1,2})\s*°?\s*C"#
        if let m = firstMatch(alt, in: text), m.count >= 2, let lo = Int(m[1]) {
            return PlateNote(text: m[0].trimmingCharacters(in: .whitespaces),
                             effect: .baroVNAVTemperatureLimit(minC: lo, maxC: nil))
        }
        return nil
    }

    // MARK: night

    static func nightRestrictions(_ text: String) -> [PlateNote] {
        let pattern = #"(?i)(Circling|Procedure|Straight-in)\s+NA\s+at\s+night(?:\s+(?:to|for)\s+[A-Za-z0-9 ,]{1,40})?"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        var out: [PlateNote] = []
        var seen = Set<String>()
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).prefix(8) {
            let s = ns.substring(with: m.range).trimmingCharacters(in: .whitespaces)
            guard seen.insert(s.uppercased()).inserted else { continue }
            out.append(PlateNote(text: s, effect: .nightRestriction(s)))
        }
        return out
    }

    // MARK: helper

    /// Capture groups of the first match, index 0 being the whole match. Empty groups become "".
    static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var out: [String] = []
        for i in 0..<m.numberOfRanges {                           // bounded by the pattern (rule 2)
            let r = m.range(at: i)
            out.append(r.location == NSNotFound ? "" : ns.substring(with: r))
        }
        return out
    }
}

/// Splits a plate note into the lines of minima it names.
enum MinimaNoteText {

    /// A line of minima as notes name it. Runway numbers and categories are not kept: the panel withholds a
    /// figure for the whole line rather than trust a category list that text extraction may have cut.
    enum Line: Equatable {
        case kinds([PlateMinima.Kind])
        /// `S-4`: the straight-in line of a VOR, NDB or localizer plate.
        case straightIn

        func covers(_ kind: PlateMinima.Kind) -> Bool {
            switch self {
            case .kinds(let k): return k.contains(kind)
            case .straightIn: return kind != .circling && kind != .sidestep
            }
        }
    }

    static let linePattern = #"LNAV\s?/\s?VNAV|(?<!Baro-)(?<!BARO-)\bVNAV|\bLPV|\bLNAV|\bLP\b|\bGLS\b|\bRNP\s?\d\.\d+|\bS-?\s?ILS|\bILS(?=\s+(?:all\s+|Cat|DA))|\bS-?\s?(?:LOC|LDA|SDF)|\bLOC(?=\s+(?:all\s+|Cat|MDA))|\bCircling|\bCIRCLING|\b[Ss]ide-?step|\bS-\d{1,2}[LRC]?\b"#

    static func line(named token: String) -> Line {
        let u = token.uppercased().filter { !$0.isWhitespace }
        if u.contains("VNAV") { return .kinds([.baroVNAV]) }
        if u.hasPrefix("LPV") { return .kinds([.lpv]) }
        if u.hasPrefix("LNAV") { return .kinds([.lnav, .gps]) }
        if u == "LP" { return .kinds([.lp]) }
        if u == "GLS" { return .kinds([.gls]) }
        if u.hasPrefix("RNP") { return .kinds([.rnpAR]) }
        if u.contains("ILS") { return .kinds([.ils]) }
        if u.contains("LDA") { return .kinds([.localizer, .ldaGS]) }
        if u.contains("LOC") || u.contains("SDF") { return .kinds([.localizer]) }
        if u.hasPrefix("CIRCLING") { return .kinds([.circling]) }
        if u.hasPrefix("SIDE") { return .kinds([.sidestep]) }
        return .straightIn
    }

    static func lines(in text: String) -> [Line] {
        ranges(of: linePattern, in: text).map { line(named: (text as NSString).substring(with: $0)) }
    }

    static func ranges(of pattern: String, in text: String) -> [NSRange] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let whole = NSRange(location: 0, length: (text as NSString).length)
        return re.matches(in: text, range: whole).prefix(64).map(\.range)       // bounded (rule 2)
    }

    static func split(_ text: String, on pattern: String) -> [String] {
        let ns = text as NSString
        var out: [String] = [], from = 0
        for r in ranges(of: pattern, in: text) {                  // bounded by `ranges` (rule 2)
            out.append(ns.substring(with: NSRange(location: from, length: r.location - from)))
            from = r.location + r.length
        }
        return out + [ns.substring(from: from)]
    }

    /// From `start` to the frequency boxes, which every plate prints under its notes.
    static func excerpt(_ text: String, from start: String.Index) -> String {
        var s = String(text[start...].prefix(900))
        if let end = s.range(of: #"\b(?:D-)?ATIS\b|\bA[WS]OS-?\w*\s+1[123]\d\.|\bAPP CON\b|\bUNICOM\b|\bCTAF\b|\b[A-Z]{3,} CENTER\b|\b[NSE][WEC]-\d, \d\d [A-Z]{3}"#,
                             options: .regularExpression) { s = String(s[..<end.lowerBound]) }
        return s.trimmingCharacters(in: .whitespaces)
    }
}

/// The remote-altimeter note, read into the change each line of minima needs.
///
/// Plates print it in many forms: `all DA 64 feet and all MDA 80 feet`, `LPV DA to 1473 feet`,
/// `S-ILS 33 DA to 266 feet; increase all MDAs 60 feet`. A figure counts only when its whole phrase is read
/// without a break. Anything else leaves that kind of altitude unread, and the panel then shows no number.
struct AltimeterRule: Equatable {
    enum Amount: Equatable { case add(Int), to(Int) }
    enum Reading: Equatable { case change(Amount), notStated, unreadable }

    struct Change: Equatable {
        /// Empty means every DA line, or every MDA line, or both.
        let lines: [MinimaNoteText.Line]
        let decision: Bool, descent: Bool
        let amount: Amount

        func covers(_ kind: PlateMinima.Kind) -> Bool {
            guard kind.usesDecisionAltitude ? decision : descent else { return false }
            return lines.isEmpty || lines.contains { $0.covers(kind) }
        }
    }

    let source: String
    let changes: [Change]
    /// `When local altimeter setting not received, procedure NA.`
    let procedureNA: Bool
    /// The note names a DA or an MDA whose figure could not be read.
    let decisionUnread: Bool, descentUnread: Bool
    /// The words left once the altitude phrases are taken out, `¤` standing for each, cut at every `increase`.
    private let clauses: [(text: String, targets: [Change])]

    static func == (l: AltimeterRule, r: AltimeterRule) -> Bool {
        l.source == r.source && l.changes == r.changes && l.procedureNA == r.procedureNA
            && l.decisionUnread == r.decisionUnread && l.descentUnread == r.descentUnread
            && l.clauses.map(\.text) == r.clauses.map(\.text)
    }

    /// Sentences that follow the altimeter note and are not part of it.
    private static let nextNote = #"(?:\.\s+|\s)(?=(?:VDP(?: and Baro-VNAV)? NA|Baro-VNAV(?: and VDP)? NA|For uncomp|For inop|For [A-Z]+ inop|When (?:ALS|VGSI)|Inop|Night [Ll]anding|DME/DME|Simultaneous|[*#] ?RVR|RVR 1800 auth)\b)|\.\s+(?=(?:Circling (?:to )?(?:NA|R|n)|Procedure NA|Straight-in|Visibility reduction)\b)"#
    private static let helicopter = #"(?i)(?:\brwy \w+,? )?\bhelicopter visibilit\w+(?: reduction)? below [^.;]{0,24}?\bNA\b|\bVisibility reduction by helicopters NA\b"#

    /// The note as printed, from its first words to the start of the next note.
    static func excerpt(_ text: String) -> String? {
        // Tempered so it starts at the nearest `when`. The reach is long because the missed-approach box can be
        // read into the middle of the sentence.
        let trigger = #"(?i)\b(?:when|if)\b(?!\s+using)(?:(?!\b(?:when|if)\b).){0,160}?(?:\bnot\b.{0,60}?\b(?:rec\w{4,6}|available)|\btower closed,? use)"#
        for r in MinimaNoteText.ranges(of: trigger, in: text).prefix(8) {        // bounded (rule 2)
            guard let at = Range(r, in: text) else { continue }
            var s = MinimaNoteText.excerpt(text, from: at.lowerBound)
            if let end = s.range(of: nextNote, options: .regularExpression) { s = String(s[..<end.lowerBound]) }
            let head = String(text[..<at.lowerBound].suffix(80)) + s.prefix(160)
            guard head.range(of: "altimeter", options: .caseInsensitive) != nil else { continue }
            if s.range(of: #"(?i)\bincrease|received\s*,?\s*procedure\s+NA"#, options: .regularExpression) != nil { return s }
        }
        return nil
    }

    init?(_ note: String) {
        let text = note.replacingOccurrences(of: Self.helicopter, with: " ", options: .regularExpression)
        let used = PlateNoteParser.firstMatch(#"(?i)\buse\s+([^,;:]{2,80}?)\s+altimeter\s+setting"#, in: text)
        source = used.map { $0.count > 1 ? $0[1] : "" } ?? ""
        let increases = text.range(of: #"(?i)\bincrease"#, options: .regularExpression) != nil
        procedureNA = !increases && text.range(of: #"(?i)received\s*,?\s*procedure\s+NA"#, options: .regularExpression) != nil
        guard increases || procedureNA else { return nil }

        var found: [Change] = [], rest: [(String, [Change])] = []
        for part in MinimaNoteText.split(text, on: #"(?i)\bincrease\b|;"#).prefix(32) {   // bounded (rule 2)
            let (left, changes) = Self.readAltitudes(part)
            found += changes
            rest.append((left, changes))
        }
        changes = found
        clauses = rest
        // `except` turns a plain list into something this cannot follow.
        let exception = text.range(of: #"(?i)\bexcept"#, options: .regularExpression) != nil
        let left = rest.map(\.0).joined(separator: " ; ")
            .replacingOccurrences(of: #"(?:HUD|AP|FD) to DA\b"#, with: " ", options: .regularExpression)
        decisionUnread = exception || left.range(of: #"\bDAs?\b|\bDA\("#, options: .regularExpression) != nil
        descentUnread = exception || left.range(of: #"\bMDAs?\b|\bMDA\("#, options: .regularExpression) != nil
    }

    /// Takes each complete altitude phrase out of `clause`, leaving `¤` where it stood.
    private static func readAltitudes(_ clause: String) -> (String, [Change]) {
        let name = "(?:" + MinimaNoteText.linePattern + #")(?:\s+\d{1,2}[LRC]?(?=[\s,*#])[*#]*)?"#
        let names = "((?:" + name + #"(?:\s*,\s*and\s+|\s*,\s*|\s+and\s+|\s*/\s*|\s+))*)"#
        // A half-height fraction from the next line of the note can land between two words, never inside one.
        // One that lands just before a figure (`1 20 feet`) leaves the figure unread.
        let loose = #"(?:[1-8]\s+(?=[A-Za-z])){0,3}"#
        let what = #"(all\s+)?"# + loose + #"\b(DAs?\s?(?:/|and)\s?MDAs?|MDAs?\s?(?:/|and)\s?DAs?|MDA(?:['’]?s)?|DAs?|MINIMA|MINIMUMS|minimums)"#
        let amount = #"\s+"# + loose + #"(to\s+)?(\d{1,5})(?:\s*(?:feet|ft)\b|(?<=\d\d)\s+[1-8]\s+feet\b|(?<=\d\d\d)(?=\s*[;,.]|\s*$))"#
        var left = clause, out: [Change] = []
        for _ in 0..<12 {                                         // bounded (rule 2)
            guard let m = PlateNoteParser.firstMatch(names + what + amount, in: left), m.count >= 6,
                  let at = left.range(of: m[0]), let feet = Int(m[5]), feet > 0 else { break }
            let lines = MinimaNoteText.lines(in: m[1])
            let absolute = !m[4].isEmpty
            // With neither `all` nor a line name, junk may have pushed the name away: trust it only where a
            // phrase can begin.
            let begins = left[..<at.lowerBound].range(of: #"(?:^|¤)[\s,]*(?:and\s+)?$"#, options: .regularExpression) != nil
            guard (!lines.isEmpty || !m[2].isEmpty || begins), absolute || feet <= 1_000 else { break }
            let u = m[3].uppercased(), both = u.hasPrefix("MINI")
            let descent = both || u.contains("MDA")
            let decision = both || u.replacingOccurrences(of: "MDA", with: "").contains("DA")
            out.append(Change(lines: lines, decision: decision, descent: descent, amount: absolute ? .to(feet) : .add(feet)))
            left.replaceSubrange(at, with: "¤ ")
        }
        return (left, out)
    }

    /// What this note does to the altitude of one line.
    func altitude(for kind: PlateMinima.Kind) -> Reading {
        guard !(kind.usesDecisionAltitude ? decisionUnread : descentUnread) else { return .unreadable }
        var amount: Amount?
        for c in changes.prefix(32) where c.covers(kind) {        // bounded (rule 2)
            if let a = amount, a != c.amount { return .unreadable }
            amount = c.amount
        }
        return amount.map { .change($0) } ?? .notStated
    }

    /// Could this note raise the visibility of `kind`? Yes unless every visibility phrase belongs to other
    /// lines. The amount is never read: a typeset fraction comes out of the PDF as loose digits.
    func mayRaiseVisibility(of kind: PlateMinima.Kind) -> Bool {
        let visibility = #"(?i)visibilit|\bRVR\b|\bSM\b|\bmiles?\b"#
        // An altitude this could not place leaves its visibility unplaced too.
        guard case .change = altitude(for: kind) else {
            return clauses.contains { $0.text.range(of: visibility, options: .regularExpression) != nil }
        }
        for clause in clauses.dropFirst().prefix(32) {            // bounded (rule 2)
            // A name left over here is not part of an altitude phrase, so it is about visibility.
            if MinimaNoteText.lines(in: clause.text).contains(where: { $0.covers(kind) }) { return true }
            guard let at = clause.text.range(of: visibility, options: .regularExpression) else { continue }
            let tail = clause.text[..<at.lowerBound].components(separatedBy: "¤").last ?? ""
            guard MinimaNoteText.lines(in: tail).isEmpty else { continue }
            // No line named before the word: it belongs to the altitudes just given, or to every line.
            if clause.targets.isEmpty {
                if MinimaNoteText.lines(in: clause.text).isEmpty { return true }
            } else if clause.targets.contains(where: { $0.covers(kind) }) { return true }
        }
        return false
    }
}
