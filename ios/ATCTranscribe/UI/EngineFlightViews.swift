import SwiftUI

/// A page about the engine that opens from a banner, with its own navigation bar.
struct EnginePage<Content: View>: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ViewBuilder var content: Content

    var body: some View {
        NavigationStack {
            content.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("engine-page-done") } }
        }
        .tint(model.palette.accent)
        .preferredColorScheme(model.theme.colorScheme)
    }
}

/// One thing that was noticed about the engine, with the numbers that show why.
struct EngineMomentContent: View {
    @EnvironmentObject var model: AppModel
    let moment: EngineMoment
    let report: EngineFlightReport
    /// The flight is still under way: what to do comes first.
    var isNow = false

    var body: some View {
        let p = model.palette
        ScrollView {
            VStack(spacing: 16) {
                if isNow { Card(title: "What to do") { steps(EngineFlightWords.whatToDo(moment, report.engine), p) } }
                Card(title: "What was heard") { heard(p) }
                if !report.points.isEmpty { EngineTimelines(report: report, moments: [moment.at], values: EngineTimelines.proof(moment.kind)) }
                words("What it can be", EngineFlightWords.canBe(moment, report.engine) + "\n\n" + EngineFlightWords.limits, "engine-moment-can-be", p)
                if !isNow { words("What to do", EngineFlightWords.afterward(moment, report.engine), "engine-moment-do", p) }
            }
            .padding(16)
        }
        .background(p.bg)
        .navigationTitle(EngineFlightWords.headline(moment)).navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { PageWarnings(except: moment.id) }
    }

    private func steps(_ all: [String], _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(all, id: \.self) { Text($0).font(EngineType.isLarge ? .body : .callout).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("engine-moment-do")
    }

    @ViewBuilder private func heard(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(EngineFlightWords.headline(moment)).font(.headline).foregroundStyle(p.text)
            Text(EngineFlightWords.what(moment, report.engine)).font(EngineType.reading).foregroundStyle(p.text)
            Text(EngineFlightWords.circumstances(moment, report.engine)).font(EngineType.small).foregroundStyle(p.textDim)
            if let now = moment.jumps, let before = moment.usualJumps { EngineJumpBars(now: now, before: before, palette: p) }
            if !moment.tones.isEmpty && !report.engine.isRadial {
                EngineTonesChart(tones: moment.tones, palette: p)
                Text(EngineFlightWords.tones).font(EngineType.small).foregroundStyle(p.textDim)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("engine-moment-heard")
    }

    private func words(_ title: String, _ text: String, _ id: String, _ p: Palette) -> some View {
        Card(title: title) {
            Text(text).font(EngineType.isLarge ? .body : .callout).foregroundStyle(p.text)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(id)
        }
    }
}

/// The engine's numbers over the flight, one picture each: they have different scales. On a radial the sound between the beats tells nothing.
struct EngineTimelines: View {
    @EnvironmentObject var model: AppModel
    let report: EngineFlightReport
    let moments: [Double]
    var values: [EngineTimeline.Value] = [.rpm, .jumps, .between]

    /// Those that show why something was noticed.
    static func proof(_ kind: EngineNotice.Kind) -> [EngineTimeline.Value] {
        switch kind {
        case .uneven: return [.rpm, .jumps]
        case .rpmSlides, .rpmDips, .rpmSwings: return [.rpm]
        case .changed, .louder, .roughSinceDrop, .loudest: return [.rpm, .between]
        }
    }

    var body: some View {
        let p = model.palette
        Card(title: "The flight") {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(values.filter { $0 != .between || !report.engine.isRadial }, id: \.self) { EngineTimeline(title: EngineFlightWords.title($0), points: report.points, value: $0, moments: moments, palette: p) }
                Text(EngineFlightWords.timeline(marks: moments.count))
                    .font(EngineType.small).foregroundStyle(p.textDim).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// One flight: how much of it was heard, what was noticed, and how RPM went.
struct EngineFlightContent: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var flight = EngineListener.shared.flight
    @Environment(\.dismiss) private var dismiss
    let report: EngineFlightReport
    @State private var isDeleting = false

    var body: some View {
        let p = model.palette, isNow = flight.isUnderWay(report), r = flight.shown(report)
        ScrollView {
            VStack(spacing: 16) {
                Card(title: "Flight") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(r.start.formatted(date: .abbreviated, time: .omitted) + ", " + EngineFlightWords.flight(r, isUnderWay: isNow))
                            .font(.callout.weight(.semibold)).foregroundStyle(p.text)
                        Text(EngineFlightWords.coverage(r)).font(EngineType.reading).foregroundStyle(p.text)
                            .accessibilityIdentifier("engine-flight-coverage")
                        ForEach(EngineFlightWords.gaps(r), id: \.self) { Text($0).font(EngineType.reading).foregroundStyle(p.text) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Card(title: "Noticed") {
                    if r.moments.isEmpty {
                        Text(EngineFlightWords.nothing(r, isUnderWay: isNow, flight.mode))
                            .font(EngineType.reading).foregroundStyle(p.text)
                            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) { ForEach(r.moments) { EngineMomentRow(moment: $0, report: r, isNow: isNow) } }
                            EngineLimitsText(palette: p)
                        }
                    }
                }
                if !r.points.isEmpty { EngineTimelines(report: r, moments: r.moments.map(\.at)) }
                if !isNow {         // it would be written again
                    Button("Delete this flight…", role: .destructive) { isDeleting = true }
                        .frame(minHeight: 44).accessibilityIdentifier("engine-flight-delete")
                }
            }
            .padding(16)
        }
        .background(p.bg)
        .navigationTitle(r.title).navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { PageWarnings() }
        .onAppear { if isNow { flight.keep() } else { flight.read(report) } }          // up to now, or: seen
        .alert("Delete this flight?", isPresented: $isDeleting) {
            Button("Delete", role: .destructive) { flight.delete(report); dismiss() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("What was noticed about the engine in it is gone for good." + (Features.engineRecorder ? " Its log under Recordings stays." : ""))
        }
    }
}

/// Below what was noticed: that this is not all there can be.
private struct EngineLimitsText: View {
    let palette: Palette

    var body: some View {
        Text(EngineFlightWords.limits).font(EngineType.small).foregroundStyle(palette.textDim).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("engine-limits")
    }
}

struct EngineMomentRow: View {
    @EnvironmentObject var model: AppModel
    let moment: EngineMoment
    let report: EngineFlightReport
    var isNow = false

    var body: some View {
        let p = model.palette
        NavigationLink { EngineMomentContent(moment: moment, report: report, isNow: isNow).environmentObject(model) } label: {
            EngineLinkLabel(title: EngineFlightWords.time(moment.date) + "  " + EngineFlightWords.headline(moment),
                            detail: EngineFlightWords.what(moment, report.engine), palette: p)
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("engine-moment-open")
    }
}

/// The last flights in which the engine was listened to.
struct EngineFlightsView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var flight = EngineListener.shared.flight

    var body: some View {
        let p = model.palette
        ScrollView {
            VStack(spacing: 16) {
                Card(title: "Flights") {
                    VStack(alignment: .leading, spacing: 8) {
                        if flight.reports.isEmpty { Text("No flights yet.").font(.callout).foregroundStyle(p.textDim) }
                        if flight.isDiskFull { Text(EngineFlightWords.diskFull).font(.callout).foregroundStyle(p.warn) }
                        ForEach(flight.reports) { r in
                            NavigationLink { EngineFlightContent(report: r).environmentObject(model) } label: {
                                EngineLinkLabel(title: "\(r.title), \(r.start.formatted(date: .abbreviated, time: .shortened))",
                                                detail: EngineFlightWords.row(flight.shown(r), isUnderWay: flight.isUnderWay(r), flight.mode), palette: p)
                            }
                            .buttonStyle(.plainHaptic)
                            .accessibilityIdentifier("engine-flight-open")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("The last \(EngineFlightStore.most) flights stay on this device. " + EngineFlightWords.nothingMeans)
                    .font(.dsLabel).foregroundStyle(p.textDim).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
        .background(p.bg)
        .safeAreaInset(edge: .bottom, spacing: 0) { PageWarnings() }
        .navigationTitle("Engine in flight").navigationBarTitleDisplayMode(.inline)
        .onAppear { flight.loadReports() }
        .accessibilityIdentifier("engine-flights")
    }
}

/// On the engine-sound screen, in flight: what the watch does, and what it noticed in this flight.
struct EngineFlightCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var flight = EngineListener.shared.flight
    let status: EngineListener.Status

    var body: some View {
        let p = model.palette
        if flight.isWatching, let stage = flight.stage, let current = flight.current {
            let report = flight.shown(current)
            Card(title: "This flight") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(EngineFlightWords.now(stage, status)).font(EngineType.strong).foregroundStyle(p.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("engine-sound-stage")
                    EngineUnmuteButton(palette: p)
                    if report.moments.isEmpty {
                        line(EngineFlightWords.nothing(report, isUnderWay: true, flight.mode), p)
                    }
                    ForEach(report.moments) { EngineMomentRow(moment: $0, report: report, isNow: true) }
                    if !report.moments.isEmpty { EngineLimitsText(palette: p) }
                    if let special = EngineFlightWords.special(report.engine) { line(special, p) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if model.isMovingFast {
            Text(Features.engineInFlightListening ? "This shows the sound and does not judge it. With a rough engine, go by your POH."
                 : "You are moving fast. This is for the ground only. With a rough engine, go by your POH.")
                .font(.headline).foregroundStyle(p.bad)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("engine-ground-only")
        }
    }

    private func line(_ text: String, _ p: Palette) -> some View {
        Text(text).font(EngineType.reading).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
    }
}
