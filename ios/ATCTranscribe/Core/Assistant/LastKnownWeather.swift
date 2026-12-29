import Foundation

/// The last METAR seen for each station, kept on disk with its observation time.
///
/// WHY. `MetarStore` is memory-only: after a relaunch with no signal — the cockpit case the assistant
/// exists for — it holds nothing, and "what's the weather at my destination" would get no answer at
/// all. This keeps the last report per station so the answer can still say what was last known, AND
/// how old it is. An old observation is shown as old, never as current; the age is part of the fact.
@MainActor
final class LastKnownWeather {
    static let shared = LastKnownWeather()

    struct Entry: Codable, Sendable, Equatable {
        let station: String
        let raw: String
        let observed: Date
        /// "VFR" / "MVFR" / "IFR" / "LIFR" / "—".
        let category: String

        func ageMinutes(now: Date = Date()) -> Int { max(0, Int(now.timeIntervalSince(observed) / 60)) }
    }

    /// Older than this is dropped: a two-day-old observation is not weather, it is history.
    static let maxAge: TimeInterval = 48 * 3600
    static let maxStations = 300

    private(set) var entries: [String: Entry] = [:]
    private let url: URL

    init(directory: URL? = nil) {
        let dir = directory ?? ((try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                               appropriateFor: nil, create: true))
                                ?? FileManager.default.temporaryDirectory)
        url = dir.appendingPathComponent("weather_lastknown.json")
        if let d = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([String: Entry].self, from: d) {
            entries = e
        }
    }

    /// Called by `MetarStore` after every successful fetch.
    func record(_ metars: [Metar], now: Date = Date()) {
        var changed = false
        for m in metars {
            guard let raw = m.rawOb, !raw.isEmpty, let epoch = m.obsEpoch else { continue }
            let e = Entry(station: m.icaoId.uppercased(), raw: raw,
                          observed: Date(timeIntervalSince1970: TimeInterval(epoch)), category: m.category.rawValue)
            if let old = entries[e.station], old.observed >= e.observed { continue }
            entries[e.station] = e
            changed = true
        }
        guard changed else { return }
        prune(now: now)
        if let d = try? JSONEncoder().encode(entries) { try? d.write(to: url, options: .atomic) }
    }

    /// The last report for an airport, accepting FAA or ICAO idents ("BOS" or "KBOS").
    func entry(_ ident: String, now: Date = Date()) -> Entry? {
        let id = ident.trimmingCharacters(in: .whitespaces).uppercased()
        guard !id.isEmpty else { return nil }
        let hit = entries[id] ?? (id.count == 3 ? entries["K" + id] : nil)
        guard let hit, now.timeIntervalSince(hit.observed) <= Self.maxAge else { return nil }
        return hit
    }

    private func prune(now: Date) {
        entries = entries.filter { now.timeIntervalSince($0.value.observed) <= Self.maxAge }
        if entries.count > Self.maxStations {
            let keep = entries.values.sorted { $0.observed > $1.observed }.prefix(Self.maxStations)
            entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.station, $0) })
        }
    }
}
