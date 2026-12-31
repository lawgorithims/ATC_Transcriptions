import SwiftUI

/// The small exclamation mark that says a newer Obelisk is out. On the logo where the logo shows, and on the
/// Settings gear on an iPhone, where the bar has no room for the logo.
struct AppUpdateMark: View {
    let palette: Palette
    var size: CGFloat = 14

    var body: some View {
        Image(systemName: "exclamationmark.circle.fill")
            .font(.system(size: size, weight: .bold))
            .symbolRenderingMode(.palette)
            .foregroundStyle(palette.bg, palette.warn)
            .accessibilityHidden(true)
    }
}

/// The logo, and behind it the update when there is one. Without one it is only the logo, not a button.
struct BrandMarkButton: View {
    let palette: Palette
    @ObservedObject var updates = AppUpdateChecker.shared
    @State private var show = false

    private var logo: some View {
        Image("BrandMark").resizable().scaledToFit()
            .frame(width: 30, height: 30)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
    }

    var body: some View {
        if let offer = updates.offer {
            Button { Haptics.impact(.light); show = true } label: {
                logo
                    .overlay(alignment: .topTrailing) { AppUpdateMark(palette: palette).offset(x: 6, y: -6) }
                    .padding(7).contentShape(Rectangle()).padding(-7)      // 44 to hit, 30 in the bar
            }
            .buttonStyle(.plainHaptic)
            .accessibilityLabel("Update available")
            .accessibilityIdentifier("app-update-button")
            .popover(isPresented: $show) {
                AppUpdateCard(offer: offer, palette: palette).padding(16).frame(width: 320)
                    .presentationCompactAdaptation(.popover)
            }
        } else {
            logo.accessibilityHidden(true)
        }
    }
}

/// What is out, and the way to it.
struct AppUpdateCard: View {
    let offer: AppUpdateOffer
    let palette: Palette
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                AppUpdateMark(palette: palette, size: 17)
                Text("Update available").font(.dsHeadline).foregroundStyle(palette.text)
            }
            if let note = offer.note {
                Text(note).font(.dsLabelBold).foregroundStyle(palette.text).fixedSize(horizontal: false, vertical: true)
            }
            Text(Self.sentence(offer, version: WhatsNew.currentVersion(), build: WhatsNew.currentBuild()))
                .font(.dsLabel).foregroundStyle(palette.textDim).fixedSize(horizontal: false, vertical: true)
            Button { Haptics.impact(.light); openURL(offer.url) } label: {
                Text(offer.source == .appStore ? "Open the App Store" : "Open TestFlight")
                    .font(.dsLabelBold).foregroundStyle(palette.text)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(palette.surfaceAlt, in: RoundedRectangle(cornerRadius: DS.Radius.r2))
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("app-update-open")
        }
    }

    static func sentence(_ o: AppUpdateOffer, version: String, build: Int) -> String {
        let out = o.source == .appStore ? "Obelisk \(o.name) is in the App Store. You have \(version)."
                                        : "Obelisk \(o.name) is in TestFlight. You have build \(build)."
        // This version cannot know which FAA cycle the next one brings, and a new cycle ends the saved plates.
        return out + " Update on the ground, before your next flight. Your logbook and chart packs stay. Then look in Downloads: saved plates may have to be downloaded again."
    }
}
