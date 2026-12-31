import SwiftUI

/// The in-flight advisory. Rides in the bottom inset beside the other banners and renders nothing
/// unless the listener has an alert. Wording is deliberately advisory: the app hears a change
/// against this aircraft's own baseline; it cannot say what is wrong, and the engine instruments
/// decide.
struct EngineSoundBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    @State private var showing: AircraftProfile?

    var body: some View {
        let p = model.palette
        if Features.engineListener, let a = listener.alert {
            HStack(spacing: 10) {
                Image(systemName: "waveform.badge.exclamationmark").foregroundStyle(p.warn)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Engine sound differs from its baseline")
                        .font(.dsLabelBold).foregroundStyle(p.text)
                    Text("Near \(MagCheckWords.rpm(a.rpm)) RPM. Check your engine instruments.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                }
                Spacer(minLength: 4)
                Button("Why") { showing = model.aircraftProfiles.first { $0.id == a.aircraftID } }
                    .font(.dsLabelBold).foregroundStyle(p.accent)
                    .buttonStyle(.plainHaptic)
                    .accessibilityIdentifier("engine-sound-why")
                Button("Snooze 10 min") { listener.snoozeAlert() }
                    .font(.dsLabelBold).foregroundStyle(p.accent)
                    .buttonStyle(.plainHaptic)
                    .accessibilityIdentifier("engine-sound-snooze")
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(.ultraThinMaterial)
            .overlay(alignment: .top) { Rectangle().fill(p.border).frame(height: 0.5) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("engine-sound-banner")
            .onAppear { Haptics.impact(.rigid) }
            .fullScreenCover(item: $showing) { a in EngineSoundSheet(aircraft: a).environmentObject(model) }
        }
    }
}

/// The hangar's engine-sound card: a mag check and the sound screen per aircraft that has engine
/// details, the in-flight switch in a build that listens in flight, and the way to the test runs in a
/// test build. Absent from a build without the engine-listener gate.
struct EngineSoundHangarCard: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    @State private var checking: AircraftProfile?
    @State private var watching: AircraftProfile?
    @State private var relearning: AircraftProfile?

    var body: some View {
        let p = model.palette
        let described = model.aircraftProfiles.filter { $0.powerplant?.isValid == true }
        Card(title: "Engine sound") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    BetaBadge(palette: p)
                    Text("A second opinion on the mag check. Your tach and your POH decide.")
                        .font(.dsLabel).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                }
                if described.isEmpty {
                    Text("Add \"Engine & prop\" details to an aircraft to check its mags by ear.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if Features.engineInFlightListening {
                        Toggle("Listen in flight", isOn: $listener.inFlightEnabled)
                            .font(.callout).tint(p.accent)
                            .accessibilityIdentifier("engine-sound-inflight")
                    }
                    Text(Features.engineInFlightListening ? inFlightLine : Self.micLine)
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(described) { a in aircraftRow(a, p) }
                }
                if Features.engineRecorder { testLink(p) }
            }
        }
        .fullScreenCover(item: $checking) { a in
            MagCheckSheet(aircraft: a).environmentObject(model)
        }
        .background(EmptyView().fullScreenCover(item: $watching) { a in
            EngineSoundSheet(aircraft: a).environmentObject(model)
        })
        .confirmationDialog("Forget the learned engine sound?", isPresented: Binding(
            get: { relearning != nil }, set: { if !$0 { relearning = nil } }), titleVisibility: .visible) {
            Button("Forget and relearn", role: .destructive) {
                if let a = relearning { listener.relearn(a) }
                relearning = nil
            }
        } message: {
            Text("Do this after engine work, a new prop, or a new place for the device in the cockpit. "
                 + "It takes about three flights to learn again.")
        }
    }

    private static let micLine = "The microphone is on only while one of these screens is open. "
        + (Features.engineRecorder ? "Nothing is sent, and only the runs under Engine test are recorded."
           : "Nothing is recorded or sent.")

    private func testLink(_ p: Palette) -> some View {
        NavigationLink { EngineTestView().environmentObject(model) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Engine test").font(.callout.weight(.semibold)).foregroundStyle(p.accent)
                    Text("Help to make this better: recorded runs at your airplane, step by step.").font(.dsLabel).foregroundStyle(p.text)
                }
                .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(p.accent)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("engine-test-open")
    }

    private var inFlightLine: String {
        guard listener.inFlightEnabled else {
            return "Off. When on, the microphone listens 8 seconds of every 30 while airborne and "
                + "learns how this engine normally sounds. Nothing is recorded or sent."
        }
        guard model.engineListenerAircraft != nil else {
            return "File a flight with an aircraft that has engine details, so the right baseline is used."
        }
        return listener.status.pilotText(listening: "Listening.")
    }

    private func aircraftRow(_ a: AircraftProfile, _ p: Palette) -> some View {
        HStack(spacing: 10) {
            Text(a.callsign.isEmpty ? a.type : a.callsign)
                .font(.callout.weight(.semibold).monospaced()).foregroundStyle(p.text)
            Spacer(minLength: 4)
            if Features.engineInFlightListening {
                Menu {
                    Button("Forget learned sound…") { relearning = a }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(p.textDim)
                }
            }
            openButton("Sound", "engine-sound-open", p) { watching = a }
            openButton("Mag check", "engine-sound-magcheck", p) { checking = a }
        }
    }

    /// Tall enough to hit in a shaking cockpit.
    private func openButton(_ title: String, _ id: String, _ p: Palette, open: @escaping () -> Void) -> some View {
        Button {
            Haptics.impact(.light)
            open()
        } label: {
            Text(title).font(.dsLabelBold).foregroundStyle(p.accent)
                .padding(.horizontal, 6).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier(id)
    }
}
