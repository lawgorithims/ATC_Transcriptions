import Foundation

struct Flight3DLayers: Equatable, Sendable {
    var trafficOn: Bool
    var airspaceOn: Bool
    var tfrsOn: Bool
    var airspaceTableLoaded: Bool
    var tfrsWithoutShape: Int
    var tfrFeedNote: String?                         // the app's own feed note, verbatim
    var trafficFeedNote: String?                     // the app's own traffic pill text, verbatim; nil = says nothing
    var contactsWithoutPosition: Int                 // reported by the feed with no position: counted, never drawn
}

enum Flight3DCover: Int, Sendable {
    case none, waitingForPosition, preparing
    case notUpdating                                 // never set by the engine; only by Flight3DWatchdog.cover
}

struct Flight3DChip: Equatable, Sendable, Identifiable {
    var id: String                                   // stable: "thermal", "awareness", "low", "poles", "edge", ...
    var text: String
    var isCaution: Bool
}

struct Flight3DStatus: Equatable, Sendable {
    var layerLine: String                            // always shown; never empty
    var chips: [Flight3DChip]                        // priority order, at most 4
    var ownshipTag: String?                          // state words only; never a number
    var cover: Flight3DCover
    var showsAttitudeCaption: Bool
    var summary: String                              // accessibility value, format in the spec (5.13):
                                                     // "contacts=6 volumes=12 awareness=on cover=none lines-dropped=0"
    /// cover = .waitingForPosition, a layer line that says so, no chips, no tag.
    ///
    /// What the screen shows before the engine has said anything. It claims nothing about traffic or airspace,
    /// because nothing is known yet; the summary keeps the engine's format so a UI test can read either.
    static let initial = Flight3DStatus(
        layerLine: Flight3DWording.waiting, chips: [], ownshipTag: nil, cover: .waitingForPosition,
        showsAttitudeCaption: Flight3DLimits.synthesiseBank,
        summary: "contacts=0 volumes=0 awareness=off cover=waitingForPosition lines-dropped=0")
}

/// Every sentence the feature can put on screen. Tests assert the marked ones verbatim.
///
/// They are in the core, not in the views, so that what the picture says about itself is decided and tested
/// with the picture: which layer is off, which heights are unknown, why the colouring stopped.
///
/// ⚠️ This is an advisory picture and the words must never promise more. No sentence here, or anywhere in the
/// feature, may use a name from `bannedWords`: each names a certified function this view is not. Two tests
/// scan every string literal of the core and of the platform files for them.
enum Flight3DWording {
    static let title = "3D view"
    static let advisoryCaption = "Advisory picture. Terrain is a 1 NM surface model with no obstacles. Not terrain avoidance."
    static let attitudeCaption = "Attitude estimated from GPS track. Not an attitude indicator."
    static let hot = "3D view is off while the device is hot."
    static let slowed = "Device hot. 3D slowed, airspace fills off."
    static let notUpdating = "Picture not updating"
    static let waiting = "Waiting for a GPS position"
    static let preparing = "Preparing terrain"
    static let cannotStart = "3D view can't start on this device."
    static let closedForChart = "3D view closed to show the chart."
    static let closedForEmergency = "3D view closed. Nearest airports are on the chart."
    static let tagSurface = "SFC"
    static let tagBelowModel = "Below the terrain model"
    static let tagNoAltitude = "No GPS altitude"
    static let ownEcho = "OWN?"
    static let lowNote = "Near the ground everything turns amber then red. It is not a warning."
    static let poles = "Traffic heights unknown: shown as poles. A pole can be at any height, including yours."
    static let terrainEdge = "Terrain data ends here (lower 48 only)."
    static let noTerrain = "No terrain data here. Airspace and traffic are still shown."
    static let bannedWords = ["synthetic vision", "SVS", "TAWS", "terrain warning"]

    private static let partSeparator = " · "

    /// Why the terrain colouring is off. Every off state is said on screen, because an uncoloured ridge must
    /// never be read as "clear of terrain".
    static func awarenessOff(_ reason: Flight3DAwarenessOff) -> String {
        switch reason {
        case .onGround: return "Terrain colouring off on the ground."
        case .belowModel: return "Terrain colouring off: you are below the terrain model."
        case .noAccuracy: return "Terrain colouring off: this receiver gives no altitude accuracy."
        case .noAltitude: return "Terrain colouring off: no current GPS altitude."
        case .altitudeUntrusted: return "Terrain colouring off: altitude not trusted."
        case .sourcesDisagree: return "Terrain colouring off: altitude sources disagree."
        case .noTerrain: return noTerrain
        }
    }

    /// waiting, preparing, notUpdating; nil for .none.
    static func cover(_ cover: Flight3DCover) -> String? {
        switch cover {
        case .none: return nil
        case .waitingForPosition: return waiting
        case .preparing: return preparing
        case .notUpdating: return notUpdating
        }
    }

    /// One line that names every layer, so that an empty sky is never mistaken for a layer that is off or a
    /// feed that is down. Parts, in order: traffic, airspace, TFRs, dropped lines.
    ///
    /// A traffic COUNT is said only when the feed vouches for it (no feed note, or contacts in range): a
    /// loading, paused or failed feed reads as the app's own sentence, never as "Traffic 0". With a layer off
    /// only its "off" is said; its notes describe a picture that is not being drawn.
    static func layerLine(layers: Flight3DLayers, traffic: Flight3DTrafficCounts, volumesShown: Int,
                          volumesRequested: Int, droppedLineSegments: Int) -> String {
        assert(traffic.shown >= 0 && traffic.inRange >= 0, "counts are never negative")
        assert(volumesShown >= 0 && volumesRequested >= 0 && droppedLineSegments >= 0, "counts are never negative")
        var parts: [String] = []
        appendTraffic(layers: layers, traffic: traffic, into: &parts)
        parts.append(airspacePart(layers: layers, shown: volumesShown, requested: volumesRequested))
        appendTfrs(layers: layers, into: &parts)
        if droppedLineSegments > 0 {
            parts.append(droppedLineSegments == 1 ? "1 line not drawn" : "\(droppedLineSegments) lines not drawn")
        }
        let line = parts.joined(separator: partSeparator)
        assert(!line.isEmpty, "the layer line always names traffic and airspace")
        return line
    }

    /// The text beside a contact. `base` is the name the 2D map shows, else the ICAO hex.
    ///
    /// ⚠️ Only the symbol forms may carry a number that reads as a height, and that number is the 2D map's
    /// own tag, verbatim. A pole or a ground disc never does: a pole is traffic whose height is NOT known,
    /// and a digit beside it would be read as one. An age (" old 20 s") is not a height, so every form but a
    /// fresh symbol may carry it. A negative age (a report stamped ahead of our clock, which a feed can send
    /// and so is not asserted) or a non-finite one is taken as 0.
    static func trafficLabel(name: String?, id: String, form: Flight3DContactForm, altitudeTag: String?,
                             verticalRateFpm: Double?, ageS: Double) -> String {
        assert(Flight3DLimits.trafficAgeTextStepS > 0 && Flight3DLimits.trafficHollowAfterS > 0,
               "the age text needs a positive step and threshold")
        let shownName = name.flatMap { $0.isEmpty ? nil : $0 }
        let base = shownName ?? id
        let old = oldSuffix(ageS: ageS.isFinite ? max(ageS, 0) : 0)
        let label: String
        switch form {
        case .ownEcho: label = ownEcho
        case .pole: label = base + old
        case .groundDisc: label = base + " GND" + old
        case .symbol: label = base + heightSuffix(altitudeTag: altitudeTag, verticalRateFpm: verticalRateFpm)
        case .hollowSymbol:
            label = base + heightSuffix(altitudeTag: altitudeTag, verticalRateFpm: verticalRateFpm) + old
        }
        assert(!label.isEmpty || base.isEmpty, "a contact with a name or an id has a label")
        return label
    }

    /// The info sheet, paragraph by paragraph. `terrainAdvisory` is the grid header's own advisory, printed verbatim.
    ///
    /// Each paragraph states one limit of the picture. The wording may be polished; a fact may not be dropped:
    /// this sheet is where the pilot learns what the bundled data omits.
    static func infoParagraphs(terrainAdvisory: String?, bankSynthesised: Bool) -> [String] {
        var out = [advisoryCaption, infoTerrainModel]
        if let terrainAdvisory, !terrainAdvisory.isEmpty { out.append(terrainAdvisory) }
        out.append(infoColours + " " + lowNote)
        out.append(contentsOf: [infoWater, infoHorizon, infoAirspaceAltitudes, infoAglLimits, infoAirspaceOmissions,
                                infoTraffic])
        if bankSynthesised { out.append(attitudeCaption) }
        assert(out.count >= infoMinParagraphs && out.first == advisoryCaption,
               "the advisory caption leads and no fixed paragraph is missing")
        assert(!out.contains(where: \.isEmpty), "no empty paragraph reaches the sheet")
        return out
    }

    // MARK: Info sheet paragraphs

    /// The paragraphs every sheet carries: the caption, the model, the colours and the six that follow.
    private static let infoMinParagraphs = 9
    private static let infoTerrainModel = "Terrain is the bundled 1 NM grid. Each square is drawn at least as high as the data says. Narrow valleys are filled in and airports in valleys can sit below it."
    private static let infoColours = "Colours: hatched amber is terrain within 1,000 ft below you, solid red within 100 ft below you or higher, after allowing for GPS error and 260 ft for the grid."
    private static let infoWater = "Water is not in the data. Sea-level areas are drawn as flat ground at 0 ft."
    private static let infoHorizon = "Heights are drawn against sea level. The horizon is not curved, so far terrain looks a little higher than it is."
    private static let infoAirspaceAltitudes = "Airspace limits are barometric altitudes. Your height here is GPS. They can differ by several hundred feet, so this view does not say whether you are inside an area."
    private static let infoAglLimits = "AGL limits are drawn as the largest volume they could cover. A limit that cannot be resolved is drawn from the surface up with a question mark."
    private static let infoAirspaceOmissions = "The bundled airspace has no Class A or E, no Mode C veil, no SFRA and no activity times for special use airspace. Areas marked (standing) come from that table; TFRs with a NOTAM number come from the FAA feed. Dashed TFRs are not yet in effect."
    private static let infoTraffic = "Traffic is drawn where it was last reported, at its height relative to yours. A pole is traffic whose height cannot be compared with yours. It can be at any height, including yours. Hollow symbols are old reports."

    // MARK: Parts

    private static func appendTraffic(layers: Flight3DLayers, traffic: Flight3DTrafficCounts, into parts: inout [String]) {
        assert(layers.contactsWithoutPosition >= 0, "counts are never negative")
        let before = parts.count
        defer { assert(parts.count > before, "traffic is named in every state: off, counted, or the feed's own note") }
        guard layers.trafficOn else { parts.append("Traffic off"); return }
        let note = layers.trafficFeedNote.flatMap { $0.isEmpty ? nil : $0 }
        if note == nil || traffic.inRange > 0 {
            parts.append(traffic.shown < traffic.inRange ? "Traffic \(traffic.shown) of \(traffic.inRange)"
                                                         : "Traffic \(traffic.shown)")
        }
        if let note { parts.append(note) }
        if layers.contactsWithoutPosition > 0 { parts.append("\(layers.contactsWithoutPosition) without position") }
    }

    private static func airspacePart(layers: Flight3DLayers, shown: Int, requested: Int) -> String {
        if !layers.airspaceTableLoaded { return "Airspace table failed to load" }
        if !layers.airspaceOn { return "Airspace off" }
        return shown < requested ? "Showing \(shown) of \(requested) airspace areas" : "Airspace \(shown)"
    }

    private static func appendTfrs(layers: Flight3DLayers, into parts: inout [String]) {
        assert(layers.tfrsWithoutShape >= 0, "counts are never negative")
        guard layers.tfrsOn else { parts.append("TFRs off"); return }
        if layers.tfrsWithoutShape == 1 {
            parts.append("1 TFR has no shape and is not drawn")
        } else if layers.tfrsWithoutShape > 1 {
            parts.append("\(layers.tfrsWithoutShape) TFRs have no shape and are not drawn")
        }
        if let note = layers.tfrFeedNote, !note.isEmpty { parts.append(note) }
    }

    /// " <tag>" and a trend arrow. The tag is the 2D map's text, so the two views cannot disagree on a number.
    private static func heightSuffix(altitudeTag: String?, verticalRateFpm: Double?) -> String {
        var out = ""
        if let altitudeTag, !altitudeTag.isEmpty { out += " " + altitudeTag }
        if let rate = verticalRateFpm, rate.isFinite, abs(rate) >= Flight3DLimits.trendThresholdFpm {
            out += rate > 0 ? " ↑" : " ↓"
        }
        return out
    }

    /// " old <n> s", n floored to the age step so the text changes at most once a step; empty for a report
    /// younger than the hollow threshold.
    private static func oldSuffix(ageS: Double) -> String {
        guard ageS >= Flight3DLimits.trafficHollowAfterS else { return "" }
        let step = Flight3DLimits.trafficAgeTextStepS
        let floored = (ageS / step).rounded(.down) * step
        // An age is bounded by the removal time in practice; the cap only keeps the Int conversion from trapping.
        return " old \(Int(min(floored, maxAgeTextS))) s"
    }

    private static let maxAgeTextS = 86_400.0
}
