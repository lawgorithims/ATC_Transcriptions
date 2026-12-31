import SwiftUI

/// The engine-sound screen: what the listener hears, and why it says what it says. Three parts,
/// top to bottom, from conclusion to raw evidence:
///  1. **Verdict and evidence.** Each condition the detector needs, ticked or flagged, with numbers.
///     "Not judging" is shown with its reason, and so is a microphone that is off, so silence is never
///     mistaken for "engine fine".
///  2. **Order comb.** Every half-order line, against this engine's own normal range once that has been
///     learned (in flight, so only where `Features.engineInFlightListening` is on). A cylinder not doing
///     its share shows as between-firing bars climbing.
///  3. **Spectrum and waterfall.** The sound as heard, in Hz, with the engine's lines marked, and
///     the last 30 seconds of it.
///
/// The microphone listens continuously while this screen is open (`EngineListener.beginWatching`),
/// on the ground too, and stops when it closes.
struct EngineSoundDetailContent: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    let aircraft: AircraftProfile

    var body: some View {
        let p = model.palette
        let f = listener.display
        ScrollView {
            VStack(spacing: 16) {
                if !Features.engineInFlightListening { EngineGroundNote(onTheGround: nil) }
                Card(title: Features.engineInFlightListening ? "Verdict" : "Engine") {
                    EngineEvidenceView(listener: listener, frame: f, gearRatio: aircraft.powerplant?.gearRatio ?? 1, palette: p)
                }
                Card(title: "Engine orders") {
                    VStack(alignment: .leading, spacing: 8) {
                        OrderCombView(frame: f, palette: p, revision: listener.displayRevision)
                            .frame(height: EngineType.isLarge ? 260 : 190)
                        OrderCombLegend(palette: p, hasBand: f.normalHighDB.isFinite)
                        Text(Self.combCaption(f))
                            .font(EngineType.small).foregroundStyle(p.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Card(title: "What the microphone hears") {
                    VStack(alignment: .leading, spacing: 6) {
                        LiveSpectrumView(frame: f, palette: p, revision: listener.displayRevision)
                            .frame(height: EngineType.isLarge ? 180 : 130)
                        WaterfallView(frame: f, palette: p, revision: listener.displayRevision)
                            .frame(height: EngineType.isLarge ? 150 : 110)
                        Text("Top: the last 2 seconds, 25 to 1,000 Hz. Ticks mark where this engine's "
                             + "tones should be at the measured RPM. Bottom: the last 30 seconds, newest at the top.")
                            .font(EngineType.small).foregroundStyle(p.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(16)
        }
        .accessibilityIdentifier("engine-sound-detail")         // here, or it takes the place of the bar's own
        .background(p.bg)
        .safeAreaInset(edge: .top, spacing: 0) { MagCheckStrip(engine: aircraft.powerplant ?? PowerplantSpec()) }
        .safeAreaInset(edge: .bottom, spacing: 0) { EngineRecordingBar() }
        // iOS plays no alert sound while the microphone is open.
        .safeAreaInset(edge: .bottom, spacing: 0) { ConvectiveAlertStrip().dynamicTypeSize(...DynamicTypeSize.accessibility1) }
        .navigationTitle("Engine sound · \(aircraft.callsign.isEmpty ? aircraft.type : aircraft.callsign)")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { listener.beginWatching(aircraft) }
        .onDisappear { listener.endWatching() }
    }

    static func combCaption(_ f: EngineDisplayFrame) -> String {
        guard f.hasLock else { return "Waiting for the engine's tones. The comb fills once the RPM is found." }
        let base = "Gray bars are the firing and prop tones every engine makes. Colored bars sit between "
            + "them, where a healthy engine is quiet, each measured against the firing tones on either "
            + "side so a cabin resonance does not tip the comparison."
        guard f.normalHighDB.isFinite else {
            guard Features.engineInFlightListening else {
                return base + " A cylinder that does not fire lifts them, but so do wind and cabin noise: high bars do "
                    + "not prove a fault, and low bars do not prove that the engine is healthy."
            }
            return base + " The normal strip appears once this engine's normal has been learned in flight "
                + "near this RPM (\(f.baselineWindows) of \(PowerplantBaseline.minWindows) windows)."
        }
        return base + " The shaded strip is where their average normally sits at this RPM, and the solid "
            + "line is where it is now. They turn amber when the average is well above normal."
    }
}

/// The mag check that goes on behind this page: what it asks for, and the way back to its buttons.
private struct MagCheckStrip: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    @Environment(\.dismiss) private var dismiss
    let engine: PowerplantSpec

    var body: some View {
        if let said = MagCheckGuide.onTheSoundPage(listener, engine) {
            let p = model.palette
            VStack(alignment: .leading, spacing: 0) {
                Text("Mag check: " + said.text)
                    .font(EngineType.strong).foregroundStyle(said.isWarning ? p.warn : p.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sound-magcheck")
                Button("Back to the mag check") { dismiss() }
                    .font(EngineType.strong).foregroundStyle(p.accent).frame(minHeight: 44)
                    .accessibilityIdentifier("sound-magcheck-back")
            }
            .padding(.horizontal, 16).padding(.top, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(p.surface)
            .overlay(alignment: .bottom) { Rectangle().fill(p.border).frame(height: 1) }
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        }
    }
}

/// The detail screen as a sheet, with its own navigation bar.
struct EngineSoundSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let aircraft: AircraftProfile

    var body: some View {
        NavigationStack {
            EngineSoundDetailContent(aircraft: aircraft)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .tint(model.palette.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .onAppear { model.isEngineScreenOpen = true }
        .onDisappear { model.isEngineScreenOpen = false }
    }
}

// MARK: - Order comb

struct OrderCombView: View {
    let frame: EngineDisplayFrame
    let palette: Palette
    let revision: Int          // a changed value redraws the canvas

    static let topDB = 10.0
    static let bottomDB = -45.0

    var body: some View {
        Canvas { ctx, size in
            let plot = CGRect(x: 30, y: 4, width: size.width - 34, height: size.height - 22)
            grid(ctx, plot)
            guard frame.hasLock else { return }
            band(ctx, plot)
            floorLine(ctx, plot)
            let slot = plot.width / CGFloat(EngineDisplayFrame.slots)
            for i in 0..<EngineDisplayFrame.slots { bar(ctx, plot, slot, i) }
        }
        .accessibilityElement()
        .accessibilityLabel(accessibilitySummary)
    }

    private func y(_ db: Double, _ plot: CGRect) -> CGFloat {
        let t = (Self.topDB - min(max(db, Self.bottomDB), Self.topDB)) / (Self.topDB - Self.bottomDB)
        return plot.minY + CGFloat(t) * plot.height
    }

    private func grid(_ ctx: GraphicsContext, _ plot: CGRect) {
        for db in stride(from: 10.0, through: -40.0, by: -10.0) {
            let yy = y(db, plot)
            ctx.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: yy)); $0.addLine(to: CGPoint(x: plot.maxX, y: yy)) },
                       with: .color(palette.hairline), lineWidth: 0.5)
            ctx.draw(Text("\(Int(db))").font(.system(size: 9)).foregroundColor(palette.textDim),
                     at: CGPoint(x: plot.minX - 4, y: yy), anchor: .trailing)
        }
        let slot = plot.width / CGFloat(EngineDisplayFrame.slots)
        for i in stride(from: 1, to: EngineDisplayFrame.slots, by: 2) {        // whole orders
            let x = plot.minX + (CGFloat(i) + 0.5) * slot
            ctx.draw(Text("\((i + 1) / 2)").font(.system(size: 9)).foregroundColor(palette.textDim),
                     at: CGPoint(x: x, y: plot.maxY + 9))
        }
    }

    /// This engine's normal range for the between-firing AVERAGE, as one strip, and where that
    /// average is now, as a solid line. The detector judges the average, so that is what is drawn
    /// against the band; single bars scatter around it.
    private func band(_ ctx: GraphicsContext, _ plot: CGRect) {
        if frame.normalHighDB.isFinite {
            let strip = CGRect(x: plot.minX, y: y(frame.normalHighDB, plot), width: plot.width,
                               height: y(frame.normalLowDB, plot) - y(frame.normalHighDB, plot))
            ctx.fill(Path(strip), with: .color(palette.textDim.opacity(0.18)))
            ctx.stroke(Path(strip), with: .color(palette.textDim), style: StrokeStyle(lineWidth: 0.8, dash: [3, 2]))
        }
        guard frame.betweenLevelDB.isFinite else { return }
        let yy = y(frame.betweenLevelDB, plot)
        let c = Self.betweenColor(palette, flagged: flagged)
        ctx.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: yy)); $0.addLine(to: CGPoint(x: plot.maxX, y: yy)) },
                   with: .color(c), lineWidth: 1.5)
    }

    /// The detector's own call on this window, not a per-bar comparison.
    private var flagged: Bool { frame.zHOR.isFinite && frame.zHOR > RoughnessMonitor.zAlert }

    private func floorLine(_ ctx: GraphicsContext, _ plot: CGRect) {
        guard frame.floorDB.isFinite else { return }
        let high = frame.floorNormalHighDB.isFinite && frame.floorDB > frame.floorNormalHighDB
        let yy = y(frame.floorDB, plot)
        ctx.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: yy)); $0.addLine(to: CGPoint(x: plot.maxX, y: yy)) },
                   with: .color(high ? palette.warn : palette.textDim),
                   style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
    }

    private func bar(_ ctx: GraphicsContext, _ plot: CGRect, _ slot: CGFloat, _ i: Int) {
        let x = plot.minX + CGFloat(i) * slot
        let kind = frame.kinds[i]
        let db = frame.lineDB[i]
        guard db.isFinite else { return }
        let top = y(db, plot)
        let rect = CGRect(x: x + slot * 0.28, y: top, width: slot * 0.44, height: plot.maxY - top)
        ctx.fill(Path(rect), with: .color(color(kind)))
    }

    private func color(_ kind: EngineDisplayFrame.Kind) -> Color {
        switch kind {
        case .firing: return palette.textDim
        case .prop: return palette.textDim.opacity(0.6)
        case .between: return Self.betweenColor(palette, flagged: flagged)
        }
    }

    /// Green says "normal", so only a build that has learned what normal is may use it.
    static func betweenColor(_ p: Palette, flagged: Bool = false) -> Color {
        flagged ? p.warn : (Features.engineInFlightListening ? p.good : p.accent)
    }

    private var accessibilitySummary: String {
        guard frame.hasLock else { return "Engine orders: waiting for the engine's tones." }
        guard frame.horDeltaDB.isFinite else {
            guard Features.engineInFlightListening else {
                return String(format: "Engine orders: between-firing tones %+.0f dB against the firing tones.", frame.horDB)
            }
            return "Engine orders: normal range still being learned."
        }
        return String(format: "Engine orders: between-firing tones %+.0f dB from this engine's normal.", frame.horDeltaDB)
    }
}

struct OrderCombLegend: View {
    let palette: Palette
    let hasBand: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                swatch(palette.textDim, "Firing and prop")
                swatch(OrderCombView.betweenColor(palette), "Between firing")
                if hasBand { swatch(palette.warn, "Well above normal") }
            }
            HStack(spacing: 12) {
                line(OrderCombView.betweenColor(palette), dashed: false, "Between-firing average now")
                if hasBand {
                    HStack(spacing: 4) {
                        Rectangle().fill(palette.textDim.opacity(0.18))
                            .overlay(Rectangle().stroke(palette.textDim, style: StrokeStyle(lineWidth: 0.8, dash: [3, 2])))
                            .frame(width: 14, height: 8)
                        Text("Its normal range").font(.dsLabelS).foregroundStyle(palette.textDim)
                    }
                }
                line(palette.textDim, dashed: true, "Noise floor")
            }
        }
    }

    private func line(_ c: Color, dashed: Bool, _ label: String) -> some View {
        HStack(spacing: 4) {
            Path { $0.move(to: CGPoint(x: 0, y: 4)); $0.addLine(to: CGPoint(x: 14, y: 4)) }
                .stroke(c, style: StrokeStyle(lineWidth: dashed ? 1 : 1.5, dash: dashed ? [4, 3] : []))
                .frame(width: 14, height: 8)
            Text(label).font(.dsLabelS).foregroundStyle(palette.textDim)
        }
    }

    private func swatch(_ c: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            Rectangle().fill(c).frame(width: 10, height: 10)
            Text(label).font(.dsLabelS).foregroundStyle(palette.textDim)
        }
    }
}

// MARK: - Spectrum and waterfall

struct LiveSpectrumView: View {
    let frame: EngineDisplayFrame
    let palette: Palette
    let revision: Int

    var body: some View {
        Canvas { ctx, size in
            let plot = CGRect(x: 0, y: 10, width: size.width, height: size.height - 24)
            axis(ctx, plot)
            guard frame.rowsFilled > 0 else { return }
            ctx.fill(area(plot), with: .color(palette.accent.opacity(0.25)))
            ctx.stroke(area(plot, closed: false), with: .color(palette.accent), lineWidth: 1)
            markers(ctx, plot)
        }
        .accessibilityElement()
        .accessibilityLabel(frame.hasLock
            ? "Live sound spectrum, engine at \(Int(frame.rpm.rounded())) RPM."
            : "Live sound spectrum, engine tones not found yet.")
    }

    static func x(_ hz: Double, _ plot: CGRect) -> CGFloat {
        plot.minX + CGFloat((hz - PowerplantDSP.fMin) / (PowerplantDSP.fMax - PowerplantDSP.fMin)) * plot.width
    }

    private func area(_ plot: CGRect, closed: Bool = true) -> Path {
        Path { path in
            let n = EngineDisplayFrame.columns
            for c in 0..<n {
                let v = CGFloat(frame.spectrumDB[c] / EngineDisplayFrame.rangeDB)   // -1…0
                let pt = CGPoint(x: plot.minX + (CGFloat(c) + 0.5) * plot.width / CGFloat(n), y: plot.minY - v * plot.height)
                if c == 0 { path.move(to: closed ? CGPoint(x: pt.x, y: plot.maxY) : pt) }
                path.addLine(to: pt)
            }
            if closed { path.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY)); path.closeSubpath() }
        }
    }

    private func axis(_ ctx: GraphicsContext, _ plot: CGRect) {
        ctx.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: plot.maxY)); $0.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY)) },
                   with: .color(palette.border), lineWidth: 0.5)
        for hz in stride(from: 100.0, through: 1000.0, by: 100.0) where hz != 900 {      // it runs into "1 kHz" on a phone
            let xx = Self.x(hz, plot)
            ctx.draw(Text(hz == 1000 ? "1 kHz" : "\(Int(hz))").font(.system(size: 9)).foregroundColor(palette.textDim),
                     at: CGPoint(x: xx, y: plot.maxY + 8), anchor: hz == 1000 ? .trailing : .center)
        }
    }

    /// Where the engine's lines should be at the measured RPM: firing in gray, between-firing in the
    /// comb's color. A tick with no peak under it is a line that is not there.
    private func markers(_ ctx: GraphicsContext, _ plot: CGRect) {
        guard frame.hasLock else { return }
        let e = frame.rpm / 60
        for i in 0..<EngineDisplayFrame.slots {
            let hz = 0.5 * Double(i + 1) * e
            guard hz >= PowerplantDSP.fMin, hz <= PowerplantDSP.fMax else { continue }
            let kind = frame.kinds[i]
            let hot = kind == .between && frame.zHOR.isFinite && frame.zHOR > RoughnessMonitor.zAlert
            let c = kind == .between ? OrderCombView.betweenColor(palette, flagged: hot) : palette.textDim
            let xx = Self.x(hz, plot)
            ctx.stroke(Path { $0.move(to: CGPoint(x: xx, y: 0)); $0.addLine(to: CGPoint(x: xx, y: 8)) },
                       with: .color(c), lineWidth: kind == .between ? 1.5 : 1)
        }
    }
}

struct WaterfallView: View {
    let frame: EngineDisplayFrame
    let palette: Palette
    let revision: Int

    var body: some View {
        Canvas { ctx, size in
            let rows = EngineDisplayFrame.rows, cols = EngineDisplayFrame.columns
            let cw = size.width / CGFloat(cols), rh = size.height / CGFloat(rows)
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(palette.surfaceAlt))
            for age in 0..<frame.rowsFilled {
                guard let start = frame.rowStart(age: age) else { continue }
                for c in 0..<cols {
                    let level = Double(1 + frame.waterfall[start + c] / EngineDisplayFrame.rangeDB)   // 0…1
                    guard level > 0.15 else { continue }
                    ctx.fill(Path(CGRect(x: CGFloat(c) * cw, y: CGFloat(age) * rh, width: cw + 0.5, height: rh + 0.5)),
                             with: .color(palette.accent.opacity(level * level)))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
        .accessibilityElement()
        .accessibilityLabel("Waterfall of the last 30 seconds of sound.")
    }
}
