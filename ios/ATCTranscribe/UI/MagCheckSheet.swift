import SwiftUI

/// The run-up mag check, measured by ear. The pilot sets run-up RPM, then taps the position the mag
/// switch is in (BOTH, then LEFT, then RIGHT) and holds each for a few seconds. The listener
/// measures RPM and the half-order roughness for each, and Compare checks the drops against the
/// limits (Lycoming SI 1132B defaults: 175 RPM max drop, 50 RPM max difference).
///
/// Advisory only. The tachometer and the POH limits decide; this is a second reading that also
/// hears what a tachometer cannot: one mag running rough with no extra RPM drop.
///
/// The microphone is open only while this sheet is (see `ListenerPowerPolicy`).
struct MagCheckSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    @Environment(\.dismiss) private var dismiss
    let aircraft: AircraftProfile

    var body: some View {
        let p = model.palette
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Card(title: "Live") { live(p) }
                    Card(title: "Mag switch position") { positions(p) }
                    if let s = listener.magSummary { Card(title: "Result") { result(s, p) } }
                    NavigationLink {
                        EngineSoundDetailContent(aircraft: aircraft)
                    } label: {
                        Label("See the sound", systemImage: "waveform").font(.dsLabelBold)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityIdentifier("magcheck-sound")
                    Text("Advisory only. Your tachometer and your POH limits decide. Hold each position "
                         + "steady for about 3 seconds; switching transients are ignored.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
            }
            .background(p.bg)
            .navigationTitle("Mag check · \(aircraft.callsign.isEmpty ? aircraft.type : aircraft.callsign)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Start over") { listener.resetMagCheck() }.accessibilityIdentifier("magcheck-reset")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(p.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .onAppear { listener.beginMagCheck(aircraft) }
        .onDisappear { listener.endMagCheck() }
        .accessibilityIdentifier("magcheck-sheet")
    }

    // MARK: live

    private func live(_ p: Palette) -> some View {
        let r = listener.latest
        let locked = (r?.isMeasured ?? false) && (r?.confidence ?? 0) >= RoughnessMonitor.minConfidence
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(locked ? r.map { Self.rpm($0.rpm) } ?? "—" : "—")
                    .font(.system(size: 40, weight: .semibold, design: .monospaced))
                    .foregroundStyle(p.text)
                Text("RPM").font(.dsLabelBold).foregroundStyle(p.textDim)
                Spacer()
                if r?.clipped == true {
                    Text("TOO LOUD").font(.dsLabelSBold).foregroundStyle(p.warn)
                }
            }
            Text(listener.status.pilotText(listening: locked ? "Listening. Hold steady." : "Listening for the engine…"))
                .font(.dsLabelS).foregroundStyle(statusColor(p))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func statusColor(_ p: Palette) -> Color {
        switch listener.status {
        case .listening: return p.good
        case .unavailable, .paused: return p.warn
        case .off, .waiting: return p.textDim
        }
    }

    // MARK: positions

    private func positions(_ p: Palette) -> some View {
        let ready = listener.magCounts.allSatisfy { $0 >= MagCheckAssist.minSamples }
        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                ForEach(MagCheckAssist.Position.allCases, id: \.rawValue) { pos in
                    positionButton(pos, p)
                }
            }
            Button {
                Haptics.impact(.medium)
                listener.finishMagCheck()
            } label: {
                Text(ready ? "Compare" : "Hold each position to compare")
                    .font(.dsLabelBold).frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(ready ? p.accent : p.surfaceAlt)
                    .foregroundStyle(ready ? p.bg : p.textDim)
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
            }
            .buttonStyle(.plainHaptic).disabled(!ready)
            .accessibilityIdentifier("magcheck-compare")
        }
    }

    private func positionButton(_ pos: MagCheckAssist.Position, _ p: Palette) -> some View {
        let selected = listener.magPosition == pos
        let n = listener.magCounts[pos.rawValue]
        let done = n >= MagCheckAssist.minSamples
        return Button {
            Haptics.impact(.light)
            listener.magPosition = pos
        } label: {
            VStack(spacing: 4) {
                Text(Self.name(pos)).font(.callout.weight(.semibold))
                Text(done ? "✓ \(n / 2) s" : (n > 0 ? "\(n / 2) s" : "—")).font(.dsLabelS)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
            .background(selected ? p.accentMuted : p.surfaceAlt)
            .foregroundStyle(selected ? p.accent : (done ? p.text : p.textDim))
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2)
                .stroke(selected ? p.accent : p.border, lineWidth: DS.Stroke.control))
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("magcheck-\(Self.name(pos).lowercased())")
    }

    // MARK: result

    private func result(_ s: MagCheckAssist.Summary, _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: s.withinLimits ? "checkmark.circle" : "exclamationmark.triangle")
                Text(s.withinLimits ? "Within limits" : "Check before flight").font(.dsLabelBold)
            }
            .foregroundStyle(s.withinLimits ? p.good : p.warn)
            row("Both", Self.rpm(s.rpmBoth) + " RPM", p)
            row("Left drop", Self.rpm(s.dropLeft) + " RPM", p)
            row("Right drop", Self.rpm(s.dropRight) + " RPM", p)
            row("Difference", Self.rpm(abs(s.dropLeft - s.dropRight)) + " RPM", p)
            if let comb = listener.magComb { combs(comb, s, p) }
            ForEach(Array(s.findings.enumerated()), id: \.offset) { _, f in
                Text(Self.explain(f)).font(.dsLabelS).foregroundStyle(p.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("magcheck-result")
    }

    /// One averaged comb per switch position. The dashed line is BOTH's between-firing average; a mag
    /// that leaves a cylinder unfired lifts its own (solid) line above it.
    private func combs(_ c: MagCheckAssist.Comb, _ s: MagCheckAssist.Summary, _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ForEach(MagCheckAssist.Position.allCases, id: \.rawValue) { pos in
                    VStack(spacing: 4) {
                        MagCombView(comb: c, position: pos, flagged: Self.isRougher(pos, s), palette: p)
                            .frame(height: 90)
                        Text(Self.rise(c, pos)).font(.dsLabelS).foregroundStyle(Self.isRougher(pos, s) ? p.warn : p.textDim)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(Self.name(pos)): between-firing tones \(Self.rise(c, pos))")
                }
            }
            Text("Each panel is the average of the windows held in that position. Gray bars are firing "
                 + "tones, colored bars sit between them. The dashed line is BOTH's between-firing level; "
                 + "a mag that leaves a plug unfired lifts its own line well above it. Differences under "
                 + "\(Int(MagCheckAssist.Limits().roughnessRiseDB)) dB are within what the RPM drop alone causes.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
    }

    static func isRougher(_ pos: MagCheckAssist.Position, _ s: MagCheckAssist.Summary) -> Bool {
        s.findings.contains { if case .rougherOn(let q, _) = $0 { return q == pos }; return false }
    }

    static func rise(_ c: MagCheckAssist.Comb, _ pos: MagCheckAssist.Position) -> String {
        guard pos != .both else { return "reference" }
        let d = c.betweenDB[pos.rawValue] - c.betweenDB[MagCheckAssist.Position.both.rawValue]
        return d.isFinite ? String(format: "%+.0f dB vs BOTH", d) : "—"
    }

    private func row(_ k: String, _ v: String, _ p: Palette) -> some View {
        HStack {
            Text(k).font(.dsLabelS).foregroundStyle(p.textDim)
            Spacer()
            Text(v).font(.callout.monospaced()).foregroundStyle(p.text)
        }
    }

    // MARK: words

    static func name(_ p: MagCheckAssist.Position) -> String {
        switch p {
        case .both: return "BOTH"
        case .left: return "LEFT"
        case .right: return "RIGHT"
        }
    }

    static func rpm(_ v: Double) -> String { v.isFinite ? String(Int(v.rounded())) : "—" }

    static func explain(_ f: MagCheckAssist.Finding) -> String {
        let limits = MagCheckAssist.Limits()
        switch f {
        case .dropExceeds(let pos, let drop):
            return "\(name(pos).capitalized) mag drop is \(rpm(drop)) RPM, over \(rpm(limits.maxDropRPM))."
        case .differenceExceeds(let d):
            return "The two mags differ by \(rpm(d)) RPM, over \(rpm(limits.maxDifferenceRPM))."
        case .noDrop(let pos):
            return "No drop on the \(name(pos).lowercased()) mag. Check the switch was on that mag. "
                + "If it was, a mag that stays live can mean a broken P-lead: have it checked before flight."
        case .rougherOn(let pos, let rise):
            return "Rougher on the \(name(pos).lowercased()) mag (\(String(format: "+%.0f", rise)) dB in the "
                + "between-cylinder tones). That pattern fits a fouled plug on that mag."
        }
    }
}

extension EngineListener.Status {
    /// One line a pilot can act on. `listening` is the caller's text for the normal case.
    func pilotText(listening: String) -> String {
        switch self {
        case .off: return "Not listening."
        case .listening: return listening
        case .waiting: return "Waiting. The microphone is off between listening windows."
        case .paused(.lowPowerMode): return "Paused: Low Power Mode is on."
        case .paused(.hot): return "Paused: the device is too hot."
        case .paused(.lowBattery): return "Paused: battery below 20% and not charging."
        case .unavailable(let why): return why
        }
    }
}

/// A small averaged order comb for one mag position.
struct MagCombView: View {
    let comb: MagCheckAssist.Comb
    let position: MagCheckAssist.Position
    let flagged: Bool
    let palette: Palette

    static let topDB = 10.0
    static let bottomDB = -45.0

    var body: some View {
        Canvas { ctx, size in
            let plot = CGRect(x: 0, y: 14, width: size.width, height: size.height - 14)
            ctx.fill(Path(plot), with: .color(palette.surfaceAlt))
            ctx.draw(Text(MagCheckSheet.name(position)).font(.system(size: 10, weight: .semibold))
                        .foregroundColor(flagged ? palette.warn : palette.textDim),
                     at: CGPoint(x: 0, y: 5), anchor: .leading)
            let n = EngineDisplayFrame.slots
            let slot = plot.width / CGFloat(n)
            let lines = comb.lineDB[position.rawValue]
            for k in 0..<n where lines[k].isFinite {
                let top = y(lines[k], plot)
                let color = comb.kinds[k] == .between ? (flagged ? palette.warn : palette.good) : palette.textDim
                ctx.fill(Path(CGRect(x: plot.minX + CGFloat(k) * slot + slot * 0.2, y: top,
                                     width: max(1, slot * 0.6), height: plot.maxY - top)), with: .color(color))
            }
            level(ctx, plot, comb.betweenDB[MagCheckAssist.Position.both.rawValue], dashed: true, palette.textDim)
            level(ctx, plot, comb.betweenDB[position.rawValue], dashed: false, flagged ? palette.warn : palette.good)
        }
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
    }

    private func y(_ db: Double, _ plot: CGRect) -> CGFloat {
        let t = (Self.topDB - min(max(db, Self.bottomDB), Self.topDB)) / (Self.topDB - Self.bottomDB)
        return plot.minY + CGFloat(t) * plot.height
    }

    private func level(_ ctx: GraphicsContext, _ plot: CGRect, _ db: Double, dashed: Bool, _ c: Color) {
        guard db.isFinite else { return }
        let yy = y(db, plot)
        ctx.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: yy)); $0.addLine(to: CGPoint(x: plot.maxX, y: yy)) },
                   with: .color(c), style: StrokeStyle(lineWidth: dashed ? 1 : 1.5, dash: dashed ? [4, 3] : []))
    }
}
