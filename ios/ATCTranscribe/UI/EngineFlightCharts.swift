import SwiftUI

/// The tones between the beats, now and before. A line at 1 shows about how loud they are when one cylinder has stopped. Not for a radial: a
/// healthy one can be louder than that.
struct EngineTonesChart: View {
    let tones: [EngineMoment.Tone]
    let palette: Palette

    private static let one = "About one stopped cylinder"
    /// Two cylinders' worth, and more is cut off.
    private static let top = 2.0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Canvas { ctx, size in draw(ctx, CGRect(x: 26, y: 8, width: size.width - 30, height: size.height - 26)) }
                .frame(height: EngineType.isLarge ? 200 : 150)
                .accessibilityElement()
                .accessibilityLabel(summary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { keys }
                VStack(alignment: .leading, spacing: 4) { keys }
            }
        }
    }

    /// The name of the line stands here, because the bars would cover it in the picture.
    @ViewBuilder private var keys: some View {
        key("Now") { RoundedRectangle(cornerRadius: 2).fill(palette.accent).frame(width: 8, height: 12) }
        key("Before") { Capsule().fill(palette.text).frame(width: 14, height: 3) }
        key(Self.one) { Rectangle().fill(palette.textDim).frame(width: 14, height: 1) }
    }

    /// The mark stands on the first line, also when large words need two.
    private func key(_ text: String, @ViewBuilder _ mark: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(" ").font(EngineType.small).frame(width: 14).overlay { mark() }
            Text(text).font(EngineType.small).foregroundStyle(palette.text)
        }
        .accessibilityHidden(true)
    }

    private func draw(_ ctx: GraphicsContext, _ plot: CGRect) {
        func y(_ v: Double) -> CGFloat { plot.maxY - CGFloat(min(max(v, 0), Self.top) / Self.top) * plot.height }
        func line(_ v: Double, _ color: Color, _ width: CGFloat) {
            ctx.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: y(v))); $0.addLine(to: CGPoint(x: plot.maxX, y: y(v))) }, with: .color(color), lineWidth: width)
        }
        for v in [0.0, 1, 2] {
            line(v, v == 1 ? palette.textDim : palette.hairline, 1)
            ctx.draw(Text("\(Int(v))").font(.system(size: 11)).foregroundColor(palette.textDim), at: CGPoint(x: plot.minX - 6, y: y(v)), anchor: .trailing)
        }
        let slot = plot.width / CGFloat(max(tones.count, 1)), bar = min(18, slot * 0.5)
        for (i, t) in tones.enumerated() {
            let x = plot.minX + (CGFloat(i) + 0.5) * slot
            if let now = t.now {
                let r = CGRect(x: x - bar / 2, y: y(now), width: bar, height: plot.maxY - y(now))
                ctx.fill(Path(roundedRect: r, cornerRadii: .init(topLeading: 3, topTrailing: 3)), with: .color(palette.accent))
            }
            if let before = t.before {
                let mark = Path(roundedRect: CGRect(x: x - bar / 2 - 3, y: y(before) - 1.5, width: bar + 6, height: 3), cornerRadius: 1.5)
                ctx.stroke(mark, with: .color(palette.surface), lineWidth: 2)       // so that it can be told from the bar behind it
                ctx.fill(mark, with: .color(palette.text))
            }
            ctx.draw(Text(Self.name(t.order)).font(.system(size: 11)).foregroundColor(palette.textDim), at: CGPoint(x: x, y: plot.maxY + 10))
        }
    }

    /// "½", "1", "1½"
    static func name(_ order: Double) -> String {
        let whole = Int(order), half = order - Double(whole) > 0.25
        return whole == 0 ? "½" : "\(whole)" + (half ? "½" : "")
    }

    private var summary: String {
        func mean(_ v: [Double]) -> String { v.isEmpty ? "unknown" : String(format: "%.1f", v.reduce(0, +) / Double(v.count)) }
        return "Tones between the beats: \(mean(tones.compactMap(\.now))) on average now, \(mean(tones.compactMap(\.before))) before."
    }
}

/// How much RPM flutters within a second, now and before.
struct EngineJumpBars: View {
    let now: Double
    let before: Double
    let palette: Palette

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 5) {
                GridRow { text("Now"); bar(now, palette.accent); text(Self.text(now)) }
                GridRow { text("Before"); bar(before, palette.textDim); text(Self.text(before)) }
            }
            // For large text on a phone.
            VStack(alignment: .leading, spacing: 5) {
                text("Now: " + Self.text(now))
                bar(now, palette.accent)
                text("Before: " + Self.text(before))
                bar(before, palette.textDim)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("RPM flutters by \(Self.text(now)) now, and by \(Self.text(before)) before.")
    }

    private func text(_ s: String) -> some View {
        Text(s).font(EngineType.small.monospacedDigit()).foregroundStyle(palette.text).fixedSize()
    }

    private func bar(_ v: Double, _ color: Color) -> some View {
        GeometryReader { g in
            UnevenRoundedRectangle(cornerRadii: .init(bottomTrailing: 4, topTrailing: 4)).fill(color)
                .frame(width: max(2, g.size.width * v / max(now, before, 1)))
        }
        .frame(minWidth: 80, minHeight: 14, maxHeight: 14)
    }

    private static func text(_ v: Double) -> String { String(format: v < 10 ? "%.1f RPM" : "%.0f RPM", v) }
}

/// One number of the engine over the flight, with the moments marked.
struct EngineTimeline: View {
    enum Value { case rpm, jumps, between }

    let title: String
    let points: [EngineFlightReport.Point]
    let value: Value
    /// Seconds after the start of the flight.
    let moments: [Double]
    let palette: Palette
    @State private var touched: Double?

    private struct Seen { let at: Double, v: Double }

    var body: some View {
        let seen = self.seen, read = touched.flatMap { nearest($0, seen) }.map { "\(text($0.v)), \(EngineFlightWords.minutes($0.at)) after the start" }
        VStack(alignment: .leading, spacing: 4) {
            Text(read.map { "\(title): \($0)" } ?? title)
                .font(EngineType.small.monospacedDigit()).foregroundStyle(palette.text)
            GeometryReader { g in
                let plot = CGRect(x: 40, y: 6, width: max(1, g.size.width - 46), height: max(1, g.size.height - 24)), xs = span, ys = Self.scale(seen.map(\.v), value)
                Canvas { ctx, _ in draw(ctx, plot, seen, xs, ys) }
                    .contentShape(Rectangle())
                    // A tap and not a drag: a finger that starts on a picture has to be able to scroll the page. A second tap there puts it away.
                    .onTapGesture { p in
                        let wide = xs.upperBound - xs.lowerBound, t = xs.lowerBound + Double(min(max((p.x - plot.minX) / plot.width, 0), 1)) * wide
                        touched = touched.map { abs($0 - t) < wide / 20 } == true ? nil : t
                    }
            }
            .frame(height: EngineType.isLarge ? 130 : 100)
        }
        .accessibilityElement()
        .accessibilityLabel(summary(seen))
        .accessibilityValue(read ?? "")
        .accessibilityAdjustableAction { way in
            touched = Self.next(from: touched.flatMap { nearest($0, seen)?.at }, isForward: way == .increment, in: seen.map(\.at), step: span.upperBound / 20)
        }
    }

    /// For a screen reader, which cannot tap a place in the picture: the next point that it reads out, a twentieth of the flight further on. It
    /// begins with the last one.
    static func next(from at: Double?, isForward: Bool, in all: [Double], step: Double) -> Double? {
        guard let at else { return all.last }
        return isForward ? all.first { $0 >= at + step } ?? all.last : all.last { $0 <= at - step } ?? all.first
    }

    private var seen: [Seen] { points.compactMap { p in number(p).map { Seen(at: p.at, v: $0) } } }
    private func number(_ p: EngineFlightReport.Point) -> Double? {
        switch value {
        case .rpm: return p.rpm
        case .jumps: return p.jumps
        case .between: return p.between
        }
    }
    /// From the start of the flight, also when the first look came minutes later.
    private var span: ClosedRange<Double> { 0...max(points.last?.at ?? 60, 60) }

    private func nearest(_ t: Double, _ all: [Seen]) -> Seen? { all.min { abs($0.at - t) < abs($1.at - t) } }
    private func text(_ v: Double) -> String {
        switch value {
        case .rpm: return "\(Int(v.rounded())) RPM"
        case .jumps: return String(format: v < 10 ? "%.1f RPM" : "%.0f RPM", v)
        case .between: return String(format: "%.1f", v)
        }
    }

    /// Round numbers around the data. RPM that hardly moves must look like it.
    static func scale(_ v: [Double], _ value: Value) -> (range: ClosedRange<Double>, step: Double) {
        guard let least = v.min(), let most = v.max() else { return (0...1, 1) }
        let low = value == .rpm ? least : 0, wide = max(most - low, value == .rpm ? 300 : value == .jumps ? 4 : 1.5)
        let step = [0.5, 1, 2, 5, 10, 20, 50, 100, 200, 500, 1_000, 2_000].first { wide / $0 <= 4 } ?? 5_000
        let bottom = value == .rpm ? ((least + most - wide) / 2 / step).rounded(.down) * step : 0
        return (bottom...max(((bottom + wide) / step).rounded(.up) * step, (most / step).rounded(.up) * step), step)
    }

    private func draw(_ ctx: GraphicsContext, _ plot: CGRect, _ seen: [Seen], _ xs: ClosedRange<Double>, _ ys: (range: ClosedRange<Double>, step: Double)) {
        func x(_ t: Double) -> CGFloat { plot.minX + CGFloat((t - xs.lowerBound) / (xs.upperBound - xs.lowerBound)) * plot.width }
        func y(_ v: Double) -> CGFloat { plot.maxY - CGFloat((v - ys.range.lowerBound) / (ys.range.upperBound - ys.range.lowerBound)) * plot.height }
        for v in stride(from: ys.range.lowerBound, through: ys.range.upperBound + 0.01, by: ys.step) {
            ctx.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: y(v))); $0.addLine(to: CGPoint(x: plot.maxX, y: y(v))) }, with: .color(palette.hairline), lineWidth: 1)
            ctx.draw(Text(ys.step < 1 ? String(format: "%.1f", v) : "\(Int(v))").font(.system(size: 11)).foregroundColor(palette.textDim),
                     at: CGPoint(x: plot.minX - 6, y: y(v)), anchor: .trailing)
        }
        for m in moments where xs.contains(m) {
            ctx.stroke(Path { $0.move(to: CGPoint(x: x(m), y: plot.minY)); $0.addLine(to: CGPoint(x: x(m), y: plot.maxY)) }, with: .color(palette.warn), lineWidth: 2)
        }
        // Where the engine was not heard for long, the line has a hole.
        ctx.stroke(Path { path in
            for (i, s) in seen.enumerated() {
                let p = CGPoint(x: x(s.at), y: y(s.v))
                if i > 0 && s.at - seen[i - 1].at < Self.hole(xs) { path.addLine(to: p) } else { path.move(to: p) }
            }
        }, with: .color(palette.accent), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        if let t = touched, let s = nearest(t, seen) {
            ctx.fill(Path(ellipseIn: CGRect(x: x(s.at) - 6, y: y(s.v) - 6, width: 12, height: 12)), with: .color(palette.surface))
            ctx.fill(Path(ellipseIn: CGRect(x: x(s.at) - 4, y: y(s.v) - 4, width: 8, height: 8)), with: .color(palette.accent))
        }
        ctx.draw(Text(EngineFlightWords.minutes(xs.upperBound)).font(.system(size: 11)).foregroundColor(palette.textDim), at: CGPoint(x: plot.maxX, y: plot.maxY + 10), anchor: .trailing)
        ctx.draw(Text("Start").font(.system(size: 11)).foregroundColor(palette.textDim), at: CGPoint(x: plot.minX, y: plot.maxY + 10), anchor: .leading)
    }

    private static func hole(_ xs: ClosedRange<Double>) -> Double { max(150, (xs.upperBound - xs.lowerBound) / 40) }

    private func summary(_ seen: [Seen]) -> String {
        guard let least = seen.map(\.v).min(), let most = seen.map(\.v).max(), let last = seen.last else { return "\(title): nothing heard." }
        return "\(title): between \(text(least)) and \(text(most)), \(text(last.v)) at the end."
    }
}
