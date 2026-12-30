import Foundation

/// Which coded row of a SID or STAR a spoken clearance loads.
///
/// ⚠️ NEVER "THE FIRST ONE". A SID or STAR is coded as several rows and they sort by name, so the first is
/// often an enroute transition ATC did not give: 680 of 2,198 SIDs and 119 of 1,962 STARs in the shipped
/// cycle have several rows and no common one. Its fixes then looked cleared in the plan and on the map.
/// A row is loaded only when it is certain; otherwise nothing is, and the pilot is told why.
enum ProcedureRowChoice: Equatable {
    case load(CIFPProcedure)
    case needsTransition
    case notPublished

    /// - Parameters:
    ///   - rows: every coded row of ONE procedure (one airport, kind and ident).
    ///   - connectingFix: where the filed route leaves a SID (its first fix) or joins a STAR (its last).
    ///   - fixes: a row's leg fixes, in order.
    static func choose(rows: [CIFPProcedure], connectingFix: String?,
                       fixes: (CIFPProcedure) -> [String]) -> ProcedureRowChoice {
        guard let only = rows.first else { return .notPublished }
        if let common = rows.first(where: { $0.isCommonSegment }) { return .load(common) }
        if rows.count == 1 { return .load(only) }
        guard let want = connectingFix?.uppercased(), !want.isEmpty else { return .needsTransition }
        // A SID's exit is its LAST fix and a STAR's entry its FIRST — see `ProcedureRoute.sidLegs`.
        let joining = rows.prefix(256).filter { row in
            guard row.isEnrouteTransition else { return false }
            let f = fixes(row)
            return (row.kind == "SID" ? f.last : f.first)?.uppercased() == want
        }
        guard joining.count == 1, let row = joining.first else { return .needsTransition }
        return .load(row)
    }

    /// What to tell the pilot when nothing was loaded, or nil when a row was.
    func problem(_ ins: ATCInstruction) -> String? {
        switch self {
        case .load:            return nil
        case .notPublished:    return Self.notPublishedText(ins)
        case .needsTransition:
            return "\(ins.kind.spokenLabel) \(ins.target) has several transitions and your route does not show "
                + "which one. Nothing loaded — use the chart."
        }
    }

    static func notPublishedText(_ ins: ATCInstruction) -> String {
        "\(ins.kind.spokenLabel) \(ins.target) isn't published at this airport — nothing loaded."
    }
}
