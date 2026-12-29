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
                    Text("Near \(MagCheckSheet.rpm(a.rpm)) RPM. Check your engine instruments.")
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
            .sheet(item: $showing) { a in EngineSoundSheet(aircraft: a).environmentObject(model) }
        }
    }
}

/// The hangar's engine-sound card: the in-flight switch, its state, and a mag check per aircraft
/// that has engine details. Absent from a build without the engine-listener gate.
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
                if described.isEmpty {
                    Text("Add \"Engine & prop\" details to an aircraft to use the run-up mag check "
                         + "and in-flight listening.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Toggle("Listen in flight", isOn: $listener.inFlightEnabled)
                        .font(.callout).tint(p.accent)
                        .accessibilityIdentifier("engine-sound-inflight")
                    Text(inFlightLine)
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(described) { a in aircraftRow(a, p) }
                }
            }
        }
        .sheet(item: $checking) { a in
            MagCheckSheet(aircraft: a).environmentObject(model)
        }
        .background(EmptyView().sheet(item: $watching) { a in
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
            Menu {
                Button("Forget learned sound…") { relearning = a }
            } label: {
                Image(systemName: "ellipsis.circle").foregroundStyle(p.textDim)
            }
            Button("Sound") {
                Haptics.impact(.light)
                watching = a
            }
            .font(.dsLabelBold).foregroundStyle(p.accent)
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("engine-sound-open")
            Button("Mag check") {
                Haptics.impact(.light)
                checking = a
            }
            .font(.dsLabelBold).foregroundStyle(p.accent)
            .buttonStyle(.plainHaptic)
            .accessibilityIdentifier("engine-sound-magcheck")
        }
    }
}
