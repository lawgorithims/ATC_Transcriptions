import SwiftUI

/// A semitransparent live-GPS strip pinned just above the bottom tab bar (app-wide, toggle in the Widgets
/// menu). Same merged source as the GPS widget — Stratux-preferred, on-device fallback — laid out as a
/// compact row. Reads only; never a 2nd GPS session.
struct GPSBottomBar: View {
    @EnvironmentObject var model: AppModel
    @State private var deviceFix: DeviceFix?
    @State private var showConstraint = false
    @State private var notSaving = false

    var body: some View {
        let p = model.palette
        let r = GPSReadout.merge(stratux: model.freshStratuxGPS, device: deviceFix)
        return HStack(spacing: 8) {
            // Full size where it fits, then smaller, then sideways scrolling: a figure is never wrapped or cut short.
            ViewThatFits(in: .horizontal) {
                boxes(r)
                boxes(r, spacing: 4).dynamicTypeSize(.xSmall)
                ScrollView(.horizontal, showsIndicators: false) { boxes(r, spacing: 4).dynamicTypeSize(.xSmall) }
            }
            Spacer(minLength: 0)
            if model.isRecording {
                RecordingIndicator(startedAt: model.recordingStartedAt, palette: p, notSaving: notSaving)
                    .modifier(BoxCell(p: p))
                    .fixedSize().layoutPriority(1)     // never squeezed: it says when a flight is not being saved
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)   // ~25% taller than before (was vertical 6, no boxes)
        .frame(maxWidth: .infinity)
        .background(p.overlay)
        .overlay(alignment: .top) { Rectangle().fill(p.hairline).frame(height: DS.Stroke.hairline) }
        .accessibilityIdentifier("gps-bottom-bar")
        .onReceive(model.deviceLocation.$fix) { deviceFix = $0 }
        .onReceive(model.flightRecorder.$persistFailed.removeDuplicates()) { notSaving = $0 }
    }

    private func boxes(_ r: GPSReadout, spacing: CGFloat = 8) -> some View {
        HStack(spacing: spacing) {
            signalBox(r)
            altBox(r)
            aglBox()
            metricBox("GS", Self.intText(r.groundSpeedKt, "kt"))
            metricBox("TRK", r.trackDeg.map { String(format: "%03.0f°", $0) } ?? "—")
            // Live progress down the filed route at the current ground speed (only while a route + fix + GS
            // exist). TIME REMAINING (ETE, a duration) to the next waypoint and to the destination — the
            // pilot's "how long until I'm there" — plus the clock ARRIVAL time at the destination (its local
            // time zone). ETE was the missing piece: the boxes used to show only clock times.
            if let eta = model.liveETAs {
                let now = Date()
                metricBox("ETE \(eta.nextIdent)", eta.nextETEText())          // time remaining to next waypoint
                metricBox("ETE \(eta.destIdent)", eta.destETEText())          // time remaining to destination
                metricBox("ARR \(eta.destIdent)", eta.destLocalText(now: now)) // clock arrival (destination local time)
            }
        }
        .fixedSize()
    }

    /// Signal box: the 4-bar indicator + the quality WORD (No signal / Weak / Marginal / Good) + the source.
    private func signalBox(_ r: GPSReadout) -> some View {
        let p = model.palette
        return HStack(spacing: 7) {
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<4, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(i < r.fixQuality.bars ? Self.qualityColor(r.fixQuality, p) : p.textDim.opacity(0.25))
                        .frame(width: 4, height: 6 + CGFloat(i) * 4)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(Self.signalWord(r.fixQuality)).font(.dsLabelBold).foregroundStyle(p.text)
                Text(sourceBadge(r.source)).font(.system(size: 9, weight: .semibold)).foregroundStyle(p.textDim).tracking(0.5)
            }
        }
        .modifier(BoxCell(p: p))
    }

    /// Height above the terrain grid, beside the MSL altitude it is derived from.
    ///
    /// Deliberately conservative and deliberately quiet about it: the value is dimmed whenever the grid
    /// or the fix can only support an approximate answer, and it shows "—" (never a stale or invented
    /// number) when there is no coverage, no GPS altitude, or the vertical accuracy is too poor to
    /// subtract anything meaningful from. A negative result — routine over forest and cities, because
    /// the source is a max-aggregated SURFACE model — is floored to "SFC" rather than being drawn as a
    /// negative altitude, which reads as an instrument fault. See TerrainElevation for the datum rule
    /// and Tools/build_terrain_grid.py for what the grid is and is not.
    @ViewBuilder private func aglBox() -> some View {
        let p = model.palette
        let result = model.aglResult
        switch result {
        case .reading(let r):
            let text = r.isBelowSurfaceModel ? "SFC" : Self.intText(r.aglFt, "ft")
            VStack(alignment: .leading, spacing: 1) {
                Text("AGL").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(p.textDim).tracking(0.5)
                Text(text).font(.callout.monospaced().weight(.semibold))
                    .foregroundStyle(r.trust == .usable ? p.text : p.textDim)
            }
            .modifier(BoxCell(p: p))
            .accessibilityIdentifier("gps-agl")
            .accessibilityLabel("Height above ground \(text), \(r.trust.rawValue) confidence")
        case .unavailable:
            metricBox("AGL", "—").accessibilityIdentifier("gps-agl")
        }
    }

    /// Format a rounded integer with a unit, or "—". Non-trapping by construction: `Int(Double)` traps
    /// on a non-finite or out-of-range value, and this bar renders numbers that ultimately originate at
    /// an untrusted network feed, so the conversion goes through `Int(exactly:)` and falls back to a dash
    /// rather than crashing the app-wide bar. (The Stratux boundary already bounds these; this is the
    /// belt to that suspenders — a defence the "no crash on bad data" rule wants at the display too.)
    static func intText(_ value: Double?, _ unit: String) -> String {
        guard let v = value, v.isFinite, let i = Int(exactly: v.rounded()) else { return "—" }
        return "\(i) \(unit)"
    }

    /// The ALT chip, which turns amber and becomes tappable when the aircraft is outside the published
    /// crossing restriction on the leg it is flying. Tapping explains which restriction, by how much,
    /// and — the part that keeps this honest — that it is GPS-derived and advisory.
    @ViewBuilder private func altBox(_ r: GPSReadout) -> some View {
        let p = model.palette
        if let w = model.constraintWarning {
            Button { showConstraint = true } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 8))
                        Text("ALT").font(.system(size: 9, weight: .semibold)).tracking(0.5)
                    }
                    .foregroundStyle(p.warn)
                    Text(Self.intText(r.altitudeFtMSL, "ft"))
                        .font(.callout.monospaced().weight(.semibold)).foregroundStyle(p.warn)
                }
                .modifier(BoxCell(p: p))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.warn, lineWidth: 1))
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("gps-alt-warning")
            .popover(isPresented: $showConstraint) { constraintDetail(w) }
        } else {
            metricBox("ALT", Self.intText(r.altitudeFtMSL, "ft"))
        }
    }

    private func constraintDetail(_ w: LegConstraintCheck.Warning) -> some View {
        let p = model.palette
        return VStack(alignment: .leading, spacing: 10) {
            Text(w.headline).font(.headline).foregroundStyle(p.text)
            Text("\(w.fix) is published \(w.limitText).")
                .font(.callout).foregroundStyle(p.text)
            Text("Advisory only. This compares your GPS altitude against the charted restriction — and "
                 + "charted altitudes are barometric, so the two differ with pressure and temperature. "
                 + "Your altimeter is the authority. Speed limits are shown but never checked, because "
                 + "ground speed is not indicated airspeed.")
                .font(.caption2).foregroundStyle(p.textDim)
            DataCurrencyBadge(sources: [CIFP.provenance])
            Button {
                model.dismissConstraintWarning()
                showConstraint = false
            } label: {
                Text("Dismiss for this leg").font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                    .background(p.surfaceAlt).foregroundStyle(p.text)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("dismiss-alt-warning")
        }
        .padding(16).frame(maxWidth: 320)
        .presentationCompactAdaptation(.popover)
    }

    private func metricBox(_ label: String, _ value: String) -> some View {
        let p = model.palette
        return VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 9, weight: .semibold)).foregroundStyle(p.textDim).tracking(0.5)
            Text(value).font(.callout.monospaced().weight(.semibold)).foregroundStyle(p.text)
        }
        .modifier(BoxCell(p: p))
    }

    private func sourceBadge(_ s: GPSReadout.Source) -> String {
        switch s { case .stratux: return "STRATUX"; case .device: return "DEVICE"; case .none: return "—" }
    }
    /// The plain-English signal word the pilot asked for, collapsing the 5 quality tiers to 4 words.
    static func signalWord(_ q: FixQuality) -> String {
        switch q {
        case .none: return "No signal"
        case .poor: return "Weak"
        case .fair: return "Marginal"
        case .good, .excellent: return "Good"
        }
    }
    private static func qualityColor(_ q: FixQuality, _ p: Palette) -> Color {
        switch q { case .none: return p.textDim; case .poor, .fair: return p.warn; default: return p.good }
    }
}

/// One boxed cell in the GPS bar — a subtle rounded chip so each datapoint reads as its own box.
private struct BoxCell: ViewModifier {
    let p: Palette
    @Environment(\.dynamicTypeSize) private var size
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, size == .xSmall ? 6 : 10).padding(.vertical, 6)
            .background(p.surface.opacity(0.55), in: RoundedRectangle(cornerRadius: DS.Radius.r2))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: DS.Stroke.hairline))
    }
}

/// The blinking red dot + elapsed M:SS driven by ONE TimelineView (shared by the GPS bar and the REC button).
/// Mounted only while recording, so there's no idle timer.
struct RecordingIndicator: View {
    let startedAt: Date?
    let palette: Palette
    /// The trail is not reaching storage. Shown for as long as it lasts: the message about it fades.
    var notSaving = false

    var body: some View {
        TimelineView(.periodic(from: startedAt ?? .now, by: 0.5)) { ctx in
            let elapsed = max(ctx.date.timeIntervalSince(startedAt ?? ctx.date), 0)
            HStack(spacing: 5) {
                Circle().fill(palette.bad)
                    .frame(width: 8, height: 8)
                    .opacity(Int(elapsed / 0.5) % 2 == 0 ? 1 : 0.25)
                Text(LoggedFlight.hms(elapsed)).font(.dsDataMono)
                    .foregroundStyle(palette.text)
                if notSaving {
                    Label("Not saving", systemImage: "exclamationmark.triangle.fill")
                        .font(.dsLabelSBold).foregroundStyle(palette.warn).fixedSize()
                }
            }
        }
    }
}

/// The REC / stop control for the Map top bar — always visible on the map surface; becomes the blinking
/// indicator + elapsed timer while recording.
struct RecordButton: View {
    @EnvironmentObject var model: AppModel
    @State private var notSaving = false
    var body: some View {
        let p = model.palette
        let rec = model.isRecording
        let held = !rec && model.heldFlight != nil     // REC then opens that flight instead of recording
        return Button {
            Haptics.impact(.medium); model.toggleFlightRecording()
        } label: {
            if rec {
                RecordingIndicator(startedAt: model.recordingStartedAt, palette: p, notSaving: notSaving)
                    .padding(.horizontal, 8).frame(height: 30)
                    .background(p.bad.opacity(0.16), in: Capsule())
            } else {
                Image(systemName: held ? "exclamationmark.circle.fill" : "record.circle")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 30, height: 30).foregroundStyle(held ? p.warn : p.bad)
            }
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("record-button")
        .accessibilityLabel(rec ? (notSaving ? "Recording, not saving. Finish flight" : "Recording. Finish flight")
                                : (held ? "Flight not saved yet. Open it" : "Record flight"))
        .onReceive(model.flightRecorder.$persistFailed.removeDuplicates()) { notSaving = $0 }
    }
}
