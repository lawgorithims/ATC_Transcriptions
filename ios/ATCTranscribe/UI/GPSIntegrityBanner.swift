import SwiftUI

/// What the GPS banner is about.
enum GPSBannerContent: Equatable {
    case alert(GPSAlert)
    case preciseLocationOff

    var headline: String {
        switch self {
        case .alert(.lost):          return "GPS signal lost"
        case .alert(.interference):  return "Possible GPS interference"
        case .alert(.falsePosition): return "GPS position may be wrong"
        case .preciseLocationOff:    return "Precise Location is off"
        }
    }

    /// `roughM`: fixes are still coming in, this wide. The app is using them, so it may not say there are none.
    func detail(displacedM: Double?, roughM: Double? = nil) -> String {
        switch self {
        case .alert(.lost):
            if let roughM {
                return String(format: "Only rough positions are coming in, good to about %.1f NM. The app keeps using them.",
                              roughM / 1852)
            }
            return "The map keeps the last position it got. Everything else keeps working."
        case .alert(.interference):
            return (roughM == nil ? "No GPS" : "Only rough positions")
                + " for over 5 minutes, and the satellites should be in view. "
                + "Use navaids or landmarks, and tell ATC."
        case .alert(.falsePosition):
            let far = displacedM.map { String(format: "about %.1f NM ", $0 / 1852) } ?? ""
            return "It moved \(far)off your flight path and stayed there. Check it against navaids or landmarks."
        case .preciseLocationOff:
            return GPSThreatClassifier.preciseLocationOffAdvisory
        }
    }

    var icon: String {
        switch self {
        case .alert(.lost):          return "location.slash.fill"
        case .alert(.interference):  return "antenna.radiowaves.left.and.right.slash"
        case .alert(.falsePosition): return "exclamationmark.triangle.fill"
        case .preciseLocationOff:    return "location.circle"
        }
    }
}

/// The GPS banner: a bar in the console's stack, never a modal over the moving map.
///
/// ⚠️ IT IS RARE ON PURPOSE. A weak signal does not open it; `GPSAlertPolicy` decides, and the GPS bar shows the
/// rest. It has two ways out, both big enough to hit in turbulence. X closes this one. Silence ends every GPS
/// alert for the flight, and the GPS bar goes on telling the truth.
struct GPSIntegrityBanner: View {
    let content: GPSBannerContent
    var displacedM: Double? = nil
    var roughM: Double? = nil
    let palette: Palette
    var onDismiss: () -> Void = {}
    var onSilence: () -> Void = {}

    private var tint: Color { content == .alert(.falsePosition) ? palette.bad : palette.warn }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: content.icon).font(.dsHeadline).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(content.headline).font(.dsLabelBold).foregroundStyle(palette.text)
                Text(content.detail(displacedM: displacedM, roughM: roughM)).font(.dsLabelS).foregroundStyle(palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if content != .preciseLocationOff {
                Button { Haptics.impact(.light); onSilence() } label: {
                    Text("Silence").font(.dsLabelBold).foregroundStyle(palette.text)
                        .padding(.horizontal, 12).frame(minWidth: 44, minHeight: 44)
                        .background(palette.surfaceAlt, in: RoundedRectangle(cornerRadius: DS.Radius.r2))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plainHaptic)
                .accessibilityLabel("Silence GPS alerts for this flight")
                .accessibilityIdentifier("gps-integrity-silence")
            }
            Button { Haptics.impact(.light); onDismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(palette.textDim)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plainHaptic)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("gps-integrity-dismiss")
        }
        // Full-width bar matching the hazard / EFB banners above it, not a floating card.
        .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(tint.opacity(0.5)).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gps-integrity-banner")
    }
}

/// Behind the signal box in the GPS bar: what the words mean, and whether alerts are on.
struct GPSStatusPopover: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let p = model.palette
        let r = model.gpsReadout
        VStack(alignment: .leading, spacing: 10) {
            Text(GPSStatusText.word(r, state: model.gpsIntegrity.state,
                                    isApproximate: model.gpsIntegrity.isApproximate, isDisplaced: model.isGPSDisplaced, now: model.gpsClock()))
                .font(.headline).foregroundStyle(p.text)
            Text(GPSStatusText.meaning(r, state: model.gpsIntegrity.state,
                                       isApproximate: model.gpsIntegrity.isApproximate,
                                       isDisplaced: model.isGPSDisplaced))
                .font(.callout).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
            if model.isGPSDisplaced {
                Button { Haptics.impact(.light); model.confirmGPSPosition() } label: {
                    Text("I checked, it is right").font(.callout.weight(.semibold)).foregroundStyle(p.text)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(p.surfaceAlt, in: RoundedRectangle(cornerRadius: DS.Radius.r2))
                }
                .buttonStyle(.plainHaptic)
                .accessibilityIdentifier("gps-position-right")
            }
            Divider()
            Text(alertLine).font(.caption).foregroundStyle(p.textDim).fixedSize(horizontal: false, vertical: true)
            Button {
                Haptics.impact(.light)
                if model.gpsAlertsOn { model.silenceGPSAlerts() } else { model.turnGPSAlertsOn() }
            } label: {
                Text(model.gpsAlertsOn ? "Silence GPS alerts" : "Turn GPS alerts on")
                    .font(.callout.weight(.semibold)).foregroundStyle(p.text)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(p.surfaceAlt, in: RoundedRectangle(cornerRadius: DS.Radius.r2))
            }
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("gps-alerts-switch")
        }
        .padding(16).frame(maxWidth: 320)
        .presentationCompactAdaptation(.popover)
    }

    private var alertLine: String {
        if !model.gpsAlertsEnabled { return "GPS alerts are off in Settings." }
        if model.gpsAlertsSilenced { return "GPS alerts are silenced for this flight." }
        return "GPS alerts are on. They are only for GPS lost for minutes in flight, or a position that looks wrong."
    }
}
