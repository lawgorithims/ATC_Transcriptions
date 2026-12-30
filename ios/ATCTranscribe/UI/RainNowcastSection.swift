import SwiftUI

/// "Precipitation, next hour" for any point on the map card: one sentence, a 60-minute intensity strip, and the
/// two facts that say how much to trust it (radar time and the echo motion used).
///
/// Lives in a `List`, so the body is a `Section`. Refreshes every `refreshSeconds` while visible, and
/// restates the minutes in between.
struct RainNowcastSection: View {
    let coord: Coord
    @EnvironmentObject var model: AppModel
    @State private var result: RainNowcast.Result?

    /// Bumped every minute so the body restates the result against the clock.
    @State private var tick = Date()

    /// The ownship poll's cadence. Each refresh is a ~1 MB frame, so faster only costs data.
    static let refreshSeconds: Double = 300

    var body: some View {
        let p = model.palette
        let _ = tick
        Section {
            if let r = result.flatMap({ RainNowcast.aged($0, now: Date()) }) {
                content(r, p)
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Reading the radar…").font(.dsLabel).foregroundStyle(p.textDim)
                }
            }
        } header: {
            Text("Precipitation, next hour")
        } footer: {
            Text(RainNowcastService.attribution
                 + " Shows precipitation already on radar; it cannot see showers that have not formed yet."
                 + " Radar cannot tell rain from snow, and light snow is often too weak to show.")
                .font(.dsLabelS).foregroundStyle(p.textDim)
        }
        .task(id: UserPoint.token(coord)) { await poll() }
        .accessibilityIdentifier("rain-nowcast-section")
    }

    @ViewBuilder private func content(_ r: RainNowcast.Result, _ p: Palette) -> some View {
        let _ = assert(r.samples.count <= RainNowcast.horizonMin + 1, "one hour of samples")
        let _ = assert(r.motion == nil || r.confidence == .tracked, "a vector means tracked")
        HStack(spacing: 10) {
            Image(systemName: Self.icon(r)).font(.dsHeadline).foregroundStyle(Self.tint(r.peak, p))
            Text(RainNowcastText.headline(r))
                .font(.dsHeadline).foregroundStyle(p.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("rain-nowcast-headline")
        }
        if !r.samples.isEmpty {
            RainNowcastStrip(samples: r.samples, palette: p)
                .frame(height: 44)
                .accessibilityHidden(true)            // the headline carries the same information
            Text(detail(r))
                .font(.dsLabelS).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func detail(_ r: RainNowcast.Result) -> String {
        assert(!r.samples.isEmpty, "detail is shown only with samples")
        assert(r.frameAt != nil, "samples come from a frame")
        var parts = [RainNowcastText.motion(r)]
        if let at = r.frameAt {
            let age = max(0, Int((Date().timeIntervalSince(at) / 60).rounded()))
            parts.append("radar \(age) min old")
        }
        return parts.joined(separator: " · ")
    }

    /// Bounded by the view's lifetime: `.task` cancels it when the section leaves the screen.
    private func poll() async {
        assert(Self.refreshSeconds >= 60, "no faster than MRMS publishes")
        assert(coord.lat.isFinite && coord.lon.isFinite, "finite point")
        while !Task.isCancelled {
            let r = await model.rainNowcast(at: coord)
            guard !Task.isCancelled else { return }
            result = r
            let next = Date().addingTimeInterval(Self.refreshSeconds)
            while !Task.isCancelled, Date() < next {                     // bounded by `refreshSeconds`
                tick = Date()
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)   // throws only on cancel
            }
        }
    }

    static func icon(_ r: RainNowcast.Result) -> String {
        assert(r.samples.count <= RainNowcast.horizonMin + 1, "one hour of samples")
        assert(r.peak == .none || RainNowcastText.isRainStatus(r.status), "a band only with rain")
        switch r.status {
        case .rainingNow: return "cloud.rain.fill"
        case .starts: return "cloud.drizzle.fill"
        case .noneNextHour: return "cloud.sun"
        case .unavailable: return "antenna.radiowaves.left.and.right.slash"
        }
    }

    static func tint(_ b: RainNowcast.Band, _ p: Palette) -> Color {
        assert(b.rawValue >= RainNowcast.Band.none.rawValue, "band in range")
        assert(b.rawValue <= RainNowcast.Band.intense.rawValue, "band in range")
        switch b {
        case .none: return p.textDim
        case .light: return p.accent
        case .moderate: return p.good
        case .heavy: return p.warn
        case .intense: return p.bad
        }
    }
}

/// One bar per minute, height by reflectivity, colour by band; ticks at 15/30/45. Unknown minutes, and
/// those past the end of an ageing forecast, are shaded grey, so they do not look dry.
struct RainNowcastStrip: View {
    let samples: [RainNowcast.Sample]
    let palette: Palette

    var body: some View {
        VStack(spacing: 2) {
            Canvas { ctx, size in draw(ctx, size) }
            HStack {
                Text("now"); Spacer(); Text("15"); Spacer(); Text("30"); Spacer(); Text("45"); Spacer(); Text("60 min")
            }
            .font(.system(size: 9, weight: .medium).monospacedDigit())
            .foregroundStyle(palette.textDim)
        }
    }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        assert(size.width >= 0 && size.height >= 0, "non-negative canvas")
        assert(samples.count <= RainNowcast.horizonMin + 1, "one hour of samples")
        let n = max(1, RainNowcast.horizonMin + 1)
        let w = size.width / CGFloat(n)
        let base = CGRect(x: 0, y: size.height - 1, width: size.width, height: 1)
        ctx.fill(Path(base), with: .color(palette.hairline))
        for s in samples.prefix(n) where !s.known {                     // bounded by the horizon
            let r = CGRect(x: CGFloat(s.minute) * w, y: 0, width: w, height: size.height - 1)
            ctx.fill(Path(r), with: .color(palette.textDim.opacity(0.2)))
        }
        if samples.count < n {                                          // `aged` dropped the minutes that passed
            let x = CGFloat(samples.count) * w
            let r = CGRect(x: x, y: 0, width: size.width - x, height: size.height - 1)
            ctx.fill(Path(r), with: .color(palette.textDim.opacity(0.2)))
        }
        for s in samples.prefix(n) where s.isRain {                     // bounded by the horizon
            // 20 dBZ → a third of the height, 55+ dBZ → full.
            let frac = min(1, max(0.33, CGFloat((s.dbz - 8) / 47)))
            let h = (size.height - 2) * frac
            let r = CGRect(x: CGFloat(s.minute) * w, y: size.height - 1 - h, width: max(1, w - 0.5), height: h)
            ctx.fill(Path(r), with: .color(RainNowcastSection.tint(s.band, palette)))
        }
        for m in [15, 30, 45] {
            let x = CGFloat(m) * w
            ctx.fill(Path(CGRect(x: x, y: 0, width: 0.5, height: size.height)),
                     with: .color(palette.hairline.opacity(0.6)))
        }
    }
}
