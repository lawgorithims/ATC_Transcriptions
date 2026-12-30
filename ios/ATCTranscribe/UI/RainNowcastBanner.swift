import SwiftUI

/// "Light precipitation starting in ~12 min" over the aircraft: a full-width bar in the console stack, never a modal,
/// in the same style as `ConvectiveAlertBanner` and ranked below it. Tap opens the point card at the
/// aircraft, where the whole hour is shown; ✕ silences it until the forecast stops calling for a start.
/// The minutes count down between refreshes, and the bar goes away once the start time has passed. On a last
/// known position it stays, and says so: the forecast is for that place.
struct RainNowcastBanner: View {
    @EnvironmentObject var model: AppModel
    let result: RainNowcast.Result
    let palette: Palette
    /// "Last GPS position 2 min ago": the rain is about there. After hours away it may be another airport.
    var positionNote: String? = nil
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        TimelineView(.periodic(from: result.computedAt ?? .now, by: 60)) { ctx in
            // Asked again each minute, because nothing redraws this by itself.
            if model.rainNowcastBanner != nil,
               let live = RainNowcast.banner(result, now: max(ctx.date, Date()),
                                             leadMin: AppModel.rainBannerLeadMin) {
                bar(live)
            }
        }
    }

    private func bar(_ result: RainNowcast.Result) -> some View {
        let tint = RainNowcastSection.tint(result.peak, palette)
        return HStack(spacing: 10) {
            Button { Haptics.impact(.light); onOpen() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "cloud.drizzle.fill").font(.dsHeadline).foregroundStyle(tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(RainNowcastText.headline(result))
                            .font(.dsHeadline).foregroundStyle(palette.text).lineLimit(2)
                            .accessibilityIdentifier("rain-banner-headline")
                        if let positionNote {
                            Text("\(positionNote). The rain is there.")
                                .font(.dsLabelS).foregroundStyle(palette.warn).lineLimit(1)
                                .accessibilityIdentifier("rain-old-position")
                        }
                        Text(RainNowcastText.motion(result) + " · radar extrapolation")
                            .font(.dsLabelS).foregroundStyle(palette.textDim).lineLimit(2)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic)
            Button { Haptics.impact(.light); onDismiss() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(palette.textDim)
            }
            .buttonStyle(.plainHaptic)
            .accessibilityLabel("Dismiss precipitation advisory")
            .accessibilityIdentifier("rain-banner-dismiss")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(tint.opacity(0.5)).frame(height: 1) }
        .accessibilityIdentifier("rain-banner")
    }
}
