import SwiftUI

/// The bar over the tab bar that says the filed flight is not packed. Tapping it opens the Flight Bag.
struct FlightPackBanner: View {
    @ObservedObject var packer: FlightPacker
    let palette: Palette
    let onOpen: () -> Void

    var body: some View {
        let p = palette
        if let n = packer.notice {
            HStack(spacing: 10) {
                Button { Haptics.impact(.light); onOpen() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: n.isDownloading ? "arrow.down.circle" : "exclamationmark.triangle.fill")
                            .foregroundStyle(p.warn)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(n.headline).font(.dsLabelBold).foregroundStyle(p.text)
                                .accessibilityIdentifier("flight-pack-headline")
                            Text(n.detail).font(.dsLabelS).foregroundStyle(p.textDim)
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plainHaptic)
                .accessibilityIdentifier("flight-pack-open")
                Button { packer.dismissNotice() } label: {
                    Image(systemName: "xmark").font(.dsLabelSBold).foregroundStyle(p.textDim)
                        .frame(width: 32, height: 32).contentShape(Rectangle())
                }
                .buttonStyle(.plainHaptic)
                .accessibilityLabel("Dismiss")
                .accessibilityIdentifier("flight-pack-dismiss")
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(p.surface)                            // solid: over a white chart a material hides the small print
            .overlay(alignment: .top) { Rectangle().fill(p.border).frame(height: 0.5) }
            .accessibilityElement(children: .contain)        // or this identifier replaces the buttons' own
            .accessibilityIdentifier("flight-pack-notice")
        }
    }
}

/// The Flight Bag's answer to "is this flight packed?", and the button that packs it.
struct FlightPackRows: View {
    @ObservedObject var packer: FlightPacker
    @ObservedObject private var library = ChartLibrary.shared
    let palette: Palette
    @State private var confirmCellular = false
    @State private var asking = false

    var body: some View {
        if let s = packer.status {
            summary(s)
            chartsRow(s)
            if s.plates.needed > 0 { platesRow(s) }
            notes(s)
            if !s.isPacked { packButton(s) }
        } else {
            HStack { ProgressView().controlSize(.small); Text("Checking this flight…").font(.dsLabel) }
                .foregroundStyle(palette.textDim)
        }
    }

    private func summary(_ s: FlightPackStatus) -> some View {
        let ready = s.isReady()
        return Label(Self.headline(s), systemImage: ready ? "checkmark.circle.fill" : s.isPacked ? "exclamationmark.circle.fill"
                                                                                          : "exclamationmark.triangle.fill")
            .font(.dsHeadline).foregroundStyle(ready ? palette.good : palette.warn)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore).accessibilityLabel(Self.headline(s))   // else the icon is read first: "Warning"
            .accessibilityIdentifier("flightbag-status")
    }

    static func headline(_ s: FlightPackStatus, asOf now: Date = Date()) -> String {
        if s.isReady(asOf: now) { return "Packed for this flight" }
        if s.hasNothing { return "No charts or plates found for this flight" }
        if s.isPacked { return s.unlocated.isEmpty ? "Packed, but expired" : "Packed, except what could not be checked" }
        return s.isDownloading ? "Packing this flight\u{2026}" : "Not packed yet"
    }

    @ViewBuilder private func chartsRow(_ s: FlightPackStatus) -> some View {
        if let c = s.charts {
            if c.needed > 0 {
                row("Charts", "\(c.current.count) of \(c.needed) on this \(DeviceName.short)", Self.dates(s.chartDates, "Cycle"),
                    done: c.isComplete, expired: s.chartDates.currency().isExpired, id: "flightbag-charts")
                if !c.older.isEmpty {
                    note("\(FlightPackNotice.count(c.older.count, "chart") ?? "") only from an older cycle: \(Self.names(c.older)). "
                         + "The map shows the old one, marked as old, until the new one is here.", "clock.arrow.circlepath")
                }
                if !c.corrected.isEmpty {
                    note("Corrected chart available: \(Self.names(c.corrected)). The map shows the one you have until the new one is here.",
                         "exclamationmark.arrow.circlepath")
                }
                if !c.missing.isEmpty { note("Missing: \(Self.names(c.missing)).", "map") }
            } else if s.notIncluded.count < FlightPacker.layers.count {
                note("No FAA chart in your subscription covers this route.", "map")
            }
        } else {
            note("The chart list could not be loaded, so the charts for this flight cannot be checked. Connect to the "
                 + "internet and tap Pack.", "wifi.slash")
        }
    }

    private func platesRow(_ s: FlightPackStatus) -> some View {
        row("Plates", "\(s.plates.needed - s.plates.missing) of \(s.plates.needed) on this \(DeviceName.short)",
            Self.dates(s.plateDates, "Cycle"), done: s.plates.missing == 0, expired: s.plateDates.currency().isExpired,
            id: "flightbag-plates")
    }

    @ViewBuilder private func notes(_ s: FlightPackStatus) -> some View {
        if !s.notIncluded.isEmpty {
            note("Not included in your subscription: \(s.notIncluded.map(\.title).joined(separator: ", ")).", "lock")
        }
        if !s.unlocated.isEmpty {
            note("Could not find \(s.unlocated.joined(separator: ", ")), so charts near there are not checked.", "questionmark.circle")
        }
        if s.isDownloading {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Downloading now").font(.dsLabelS) }
                .foregroundStyle(palette.textDim)
        } else if s.link == .needsWiFi, s.bytesToGet > 0 {
            note(s.comesByItself ? "Waiting for Wi-Fi. Downloads are set to Wi-Fi only." : Self.notByItself, "wifi.exclamationmark")
        } else if s.link == .offline, !s.isPacked {
            note("No internet connection. " + (s.comesByItself ? "What is missing downloads when one returns." : Self.notByItself),
                 "wifi.slash")
        } else if let why = s.problem { note(why, "exclamationmark.circle") }
        if s.platesOff {
            note("Approach plates are switched off in Data activity, so none arrive until you switch them on there.", "pause.circle")
        }
    }

    static let notByItself = "Not everything that is missing downloads by itself. Tap Pack before you go."

    private func packButton(_ s: FlightPackStatus) -> some View {
        Button {
            Haptics.impact(.medium)
            asking = true
            Task { await tapped(); asking = false }
        } label: {
            Label(Self.packTitle(s, building: library.usingFAA), systemImage: "arrow.down.circle.fill").font(.dsLabelBold)
        }
        .disabled(asking || s.isDownloading)
        .accessibilityIdentifier("flightbag-pack")
        .confirmationDialog("Download without Wi-Fi?", isPresented: $confirmCellular, titleVisibility: .visible) {
            Button("Download anyway (\(Self.size(s.bytesToGet)))") { Task { await packer.packNow(anyLink: true) } }
            Button("Wait for Wi-Fi", role: .cancel) { Task { await packer.packNow() } }
        } message: {
            Text("The charts still needed for this flight are \(Self.size(s.bytesToGet)). Downloading them now may use your mobile data.")
        }
    }

    /// Asked for at the tap: the connection may have changed since the screen was drawn.
    private func tapped() async {
        await packer.refresh()
        guard let s = packer.status else { return }
        if s.link == .needsWiFi, s.bytesToGet > 0 { confirmCellular = true } else { await packer.packNow() }
    }

    static func packTitle(_ s: FlightPackStatus, building: Bool) -> String {
        let left = [s.bytesToGet > 0 ? "\(size(s.bytesToGet)) of charts" : nil, FlightPackNotice.count(s.plates.missing, "plate")]
            .compactMap { $0 }.joined(separator: " and ")
        return (building ? "Build and pack" : "Pack") + (left.isEmpty ? " this flight" : " \(left)")
    }

    static func dates(_ d: DataProvenance, _ what: String) -> String {
        guard !d.cycle.isEmpty else { return "Cycle unknown" }
        guard let end = d.expires else { return "\(what) \(d.cycle)" }
        return "\(what) \(d.cycle), \(d.currency().isExpired ? "expired" : "good until") \(day.string(from: end))"
    }

    static func names(_ list: [ChartCatalog.Entry]) -> String { names(list.map(\.id)) }
    /// "New_York_SEC" → "New York". At most a dozen, then how many more.
    static func names(_ ids: [String]) -> String {
        let short = ids.prefix(12).map { id in
            id.replacingOccurrences(of: "_SEC", with: "").replacingOccurrences(of: "ENR_L", with: "IFR low L")
                .replacingOccurrences(of: "ENR_H", with: "IFR high H").replacingOccurrences(of: "_", with: " ")
        }
        return short.joined(separator: ", ") + (ids.count > 12 ? " and \(ids.count - 12) more" : "")
    }

    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
    private static let day: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM d"; f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private func row(_ title: String, _ value: String, _ dates: String, done: Bool, expired: Bool, id: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout).foregroundStyle(palette.text)
                Text(dates).font(.dsLabelS).foregroundStyle(expired ? palette.bad : palette.textDim)
            }
            Spacer()
            Text(value).font(.dsLabel).foregroundStyle(done ? palette.good : palette.warn)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private func note(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon).font(.dsLabelS).foregroundStyle(palette.textDim)
            .fixedSize(horizontal: false, vertical: true)
    }
}
