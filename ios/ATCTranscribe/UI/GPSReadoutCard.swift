import SwiftUI

/// On-screen GPS readout — signal quality, altitude (ft MSL), ground speed (kt) and track (°) — merged from
/// the Stratux fix (preferred, richer) or the on-device CoreLocation fix (the contingency for pilots with NO
/// Stratux), else "no fix". A floating widget (enable it from the Widgets menu). Reads only; never a 2nd GPS.
struct GPSReadoutCard: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let r = model.gpsReadout
        Card(title: "GPS") {
            signal(r)
            KV(r.isLastKnown || r.isAltitudeOld ? "Last altitude" : "Altitude", r.altitudeFtMSL.map { "\(Int($0.rounded())) ft" } ?? "—")
            KV(r.isLastKnown || r.isSpeedOld ? "Last ground speed" : "Ground speed", r.groundSpeedKt.map { "\(Int($0.rounded())) kt" } ?? "—")
            KV(r.isLastKnown || r.isTrackOld ? "Last track" : "Track", r.trackDeg.map { String(format: "%03.0f°", $0) } ?? "—")
        }
        .accessibilityIdentifier("gps-card")
    }

    /// 4-bar quality indicator + a source-specific quality string + a source badge (STRATUX / DEVICE GPS /
    /// ACQUIRING…) so the pilot always knows which fix is being shown.
    @ViewBuilder private func signal(_ r: GPSReadout) -> some View {
        let p = model.palette
        let q = GPSStatusText.quality(r, state: model.gpsIntegrity.state)
        HStack(spacing: 10) {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(i < q.bars ? Self.qualityColor(q) : p.textDim.opacity(0.25))
                        .frame(width: 4, height: 6 + CGFloat(i) * 4)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(qualityText(r)).font(.dsLabelBold).foregroundStyle(p.text)
                Text(sourceLabel(r.source)).font(.dsLabelS).foregroundStyle(p.textDim).tracking(0.6)
            }
            Spacer()
        }
    }

    private func qualityText(_ r: GPSReadout) -> String {
        if r.isLastKnown { return GPSStatusText.word(r, state: .unreliable, isApproximate: false, now: model.gpsClock()) }
        switch r.source {
        case .stratux:
            let sats = r.satellites.map { " · \($0) sat" } ?? ""
            return (model.stratuxGPS?.fixLabel ?? r.fixQuality.label) + sats     // "3D GPS · 11 sat" / "WAAS · …"
        case .device:
            let word = GPSStatusText.word(r, state: model.gpsIntegrity.state,
                                          isApproximate: model.gpsIntegrity.isApproximate, isDisplaced: model.isGPSDisplaced, now: model.gpsClock())
            return r.horizontalAccuracyM.map { "\(word) · ±\(Int($0.rounded())) m" } ?? word
        case .none:
            return "No fix"
        }
    }

    private func sourceLabel(_ s: GPSReadout.Source) -> String {
        switch s {
        case .stratux: return "STRATUX"
        case .device:  return "DEVICE GPS"
        case .none:    return "ACQUIRING…"
        }
    }

    private static func qualityColor(_ q: FixQuality) -> Color {
        switch q {
        case .none:            return .gray
        case .poor:            return .orange
        case .fair:            return .yellow
        case .good, .excellent: return .green
        }
    }
}
