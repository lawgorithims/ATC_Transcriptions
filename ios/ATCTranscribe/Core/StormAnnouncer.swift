import Foundation

/// Decides when a storm warning is worth a sound, so the pilot looking outside learns of it once.
///
/// A warning is new when its storm has not been announced, or was announced only as "too close" and is
/// now one the track goes into. Nothing else is: a storm that drifts in and out across the 20 NM line, or
/// between red and amber, was heard the first time, and a banner that keeps chiming gets ignored.
struct StormAnnouncer {

    private struct Heard {
        var kind: ConvectiveThreat.Kind
        let isRadar: Bool
        var at: Coord
        var seen: Date
    }

    /// Announced storms by `ConvectiveCell.dismissKey`, so a reissued bulletin is a new one.
    private var heard: [String: Heard] = [:]

    /// A radar cell is named after its position and is renamed as it drifts. One found this close to where
    /// an announced cell just vanished is the same storm.
    static let sameStormNm = 12.0
    /// A storm missing from the feeds this long is forgotten. Shorter gaps are a feed that hiccuped.
    static let forgetAfterMin = 15.0
    static let maxHeard = 256

    /// The most urgent warning in `threats` (worst first) that has not been announced, or nil. All of them
    /// count as announced afterwards: one sound for one look at the banner. `live` is every cell in the feeds.
    mutating func newWarning(in threats: [ConvectiveThreat], live: [ConvectiveCell],
                             now: Date) -> ConvectiveThreat? {
        if !heard.isEmpty { follow(live, now: now) }
        var lead: ConvectiveThreat?
        for t in threats.prefix(ConvectiveAlert.maxCells) {              // bounded (rule 2)
            let key = t.cell.dismissKey
            let before = heard[key]?.kind
            if before == nil || (before == .proximity && t.kind == .penetration) { lead = lead ?? t }
            note(key, Heard(kind: t.kind, isRadar: t.cell.source == .radar, at: t.cell.centroid, seen: now))
        }
        return lead
    }

    /// Remember a storm at the worst it has been announced as.
    private mutating func note(_ key: String, _ h: Heard) {
        var h = h
        if heard[key]?.kind == .penetration { h.kind = .penetration }
        if heard[key] == nil, heard.count >= Self.maxHeard,
           let oldest = heard.min(by: { $0.value.seen < $1.value.seen })?.key {
            heard[oldest] = nil
        }
        heard[key] = h
    }

    /// Bring the announced storms up to date with the feeds: seen again, renamed, or gone long enough to forget.
    private mutating func follow(_ live: [ConvectiveCell], now: Date) {
        var byKey: [String: ConvectiveCell] = [:]
        for c in live { byKey[c.dismissKey] = c }                        // bounded by the feeds' own caps
        let radar = live.filter { $0.source == .radar }
        let old = heard
        heard = [:]
        for (key, h) in old {                                            // bounded by maxHeard (rule 2)
            var h = h
            if let c = byKey[key] {
                h.at = c.centroid; h.seen = now
                note(key, h)
            } else if h.isRadar, let c = Self.nearest(radar, to: h.at) {
                h.at = c.centroid; h.seen = now
                note(c.dismissKey, h)
            } else if now.timeIntervalSince(h.seen) <= Self.forgetAfterMin * 60 {
                note(key, h)
            }
        }
    }

    private static func nearest(_ cells: [ConvectiveCell], to here: Coord) -> ConvectiveCell? {
        cells.map { (cell: $0, nm: Geo.nmBetween(here, $0.centroid)) }
            .filter { $0.nm <= sameStormNm }
            .min { $0.nm < $1.nm }?.cell
    }
}
