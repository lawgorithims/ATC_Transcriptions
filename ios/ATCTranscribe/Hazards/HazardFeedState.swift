import Foundation

/// How complete and how recent a polled hazard feed is. Shared by the TFR and storm feeds, so a view can
/// tell "none reported" apart from "not known". Only `.ok` may be read as "there are none".
enum HazardFeedState: Sendable, Equatable {
    case idle                                        // feed off
    case loading(since: Date?)                       // first fetch running; what is shown dates from `since`
    case ok                                          // last fetch complete
    case partial(missing: [String], since: Date?)    // these could not be updated; last complete at `since`
    case failed(since: Date?, reason: String)        // nothing updated; what is shown dates from `since`

    /// True only when an empty list really means there are none.
    var mayReportNone: Bool { self == .ok }

    /// One short line for the pilot, or nil when there is nothing to warn about.
    /// `subject` is plural and starts the sentence: "TFRs", "Storm reports".
    func note(_ subject: String, now: Date = Date()) -> String? {
        switch self {
        case .idle, .ok:
            return nil
        case .loading(let since):
            guard let since else { return "\(subject) loading" }
            return "\(subject) from \(Self.ageText(since, now: now)) ago, updating"
        case .partial(let missing, let since):
            let what = missing.count > 3 ? "\(missing.count)" : missing.joined(separator: ", ")
            let last = since.map { "Last complete \(Self.ageText($0, now: now)) ago." } ?? "Never complete."
            return "\(subject) incomplete: \(what) not updated. \(last)"
        case .failed(let since, _):
            guard let since else { return "\(subject) unavailable. There may be some not shown." }
            return "\(subject) not updated for \(Self.ageText(since, now: now))"
        }
    }

    /// "4 min", "2 h", "2 h 10 min". A clock that disagrees reads as 0 min, never as a negative age.
    static func ageText(_ since: Date, now: Date) -> String {
        let raw = now.timeIntervalSince(since) / 60
        guard raw.isFinite, raw < 1_000_000 else { return "unknown time" }
        let minutes = max(0, Int(raw))
        if minutes < 60 { return "\(minutes) min" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(rest) min"
    }
}
