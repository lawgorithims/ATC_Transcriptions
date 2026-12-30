import SwiftUI

/// Presented (via `.sheet(item: $model.pendingLoggedFlight)`) when the pilot taps REC on a running
/// recording, or for a flight recovered after a crash: review the trip, tag the aircraft, add notes,
/// then save it to the logbook — or discard it.
///
/// Over a LIVE recording the recorder is still running (see `AppModel.toggleFlightRecording`), so the
/// top-right X closes the sheet and the flight carries on — the way back from a mistaken tap on REC.
/// Over a stopped flight "Close and keep for later" does the same job, so the map is never locked behind
/// a save that will not work.
/// Save sits at the bottom, a full-width button, away from the X.
struct SaveFlightSheet: View {
    @EnvironmentObject var model: AppModel
    let flight: LoggedFlight
    /// Read once when the sheet opens. True when a recording is still running underneath it, which is
    /// the only case where closing without an answer makes sense.
    private let live: Bool
    @State private var callsign: String
    @State private var type: String
    @State private var notes: String
    @State private var confirmDiscard = false
    /// Why the last tap on Save did not work. The recorder has stopped by then, so the X gives way to
    /// "Close and keep for later".
    @State private var saveFailure: String?

    init(flight: LoggedFlight, live: Bool) {
        self.flight = flight
        self.live = live
        _callsign = State(initialValue: flight.aircraftCallsign ?? "")
        _type = State(initialValue: flight.aircraftType ?? "")
        _notes = State(initialValue: flight.notes)
    }

    var body: some View {
        let p = model.palette
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if live, saveFailure == nil {
                        Label("Still recording. Close to keep recording, or save the flight as shown here.",
                              systemImage: "record.circle")
                            .font(.dsLabelS).foregroundStyle(p.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("save-flight-still-recording")
                    } else {
                        Label("This flight is not in the logbook yet. Save or discard it before you record another.",
                              systemImage: "exclamationmark.circle")
                            .font(.dsLabelS).foregroundStyle(p.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Card(title: "Trip") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(flight.routeSummary).font(.dsHeadline).foregroundStyle(p.text)
                            KV("Duration", flight.durationText)
                            KV("Distance", flight.distanceText)
                            KV("Max speed", flight.maxSpeedText)
                            KV("Avg speed", flight.avgSpeedText)
                            KV("Max altitude", flight.maxAltText)
                            KV("Stops", "\(flight.stops.count)")
                        }
                    }
                    Card(title: "Aircraft") {
                        Menu {
                            Button("Not recorded") { callsign = ""; type = "" }
                            ForEach(model.aircraftProfiles) { a in
                                Button(a.displayLine) { callsign = a.callsign; type = a.type }
                            }
                        } label: {
                            HStack {
                                Text(aircraftLabel).foregroundStyle(p.text)
                                Spacer(); Image(systemName: "chevron.up.chevron.down").font(.dsLabel).foregroundStyle(p.textDim)
                            }
                        }
                        .accessibilityIdentifier("save-flight-aircraft")
                    }
                    Card(title: "Notes") {
                        TextEditor(text: $notes).frame(minHeight: 90).scrollContentBackground(.hidden)
                            .foregroundStyle(p.text)
                    }
                }
                .padding(16)
            }
            .background(p.bg)
            .navigationTitle("Save flight")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    if let saveFailure {
                        Label(saveFailure, systemImage: "exclamationmark.triangle.fill")
                            .font(.dsLabel).foregroundStyle(p.warn)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("save-flight-failed")
                    }
                    Button { save() } label: {
                        Text("Save flight").font(.dsHeadline).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent).tint(p.accent)
                    .accessibilityIdentifier("logbook-save")
                    if !live || saveFailure != nil {
                        Button { closeForLater() } label: {
                            Text("Close and keep for later").font(.dsHeadline)
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered).tint(p.accent)
                        .accessibilityIdentifier("save-flight-later")
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(p.bg)
            }
            // Discard sits where Cancel usually does, and it ends the recording and erases the flight.
            .alert("Discard this flight?", isPresented: $confirmDiscard) {
                Button("Discard flight", role: .destructive) { discard() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(live && saveFailure == nil ? "The recording stops and the flight is erased. It cannot be brought back."
                                                : "The flight is erased. It cannot be brought back.")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard", role: .destructive) { confirmDiscard = true }
                        .accessibilityIdentifier("save-flight-discard")
                }
                if live, saveFailure == nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { Haptics.impact(.light); model.keepRecording() } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("Close and keep recording")
                        .accessibilityIdentifier("save-flight-close")
                    }
                }
            }
        }
    }

    private var aircraftLabel: String {
        let parts = [callsign, type].filter { !$0.isEmpty }
        return parts.isEmpty ? "Not recorded" : parts.joined(separator: " · ")
    }

    private func save() {
        Haptics.impact(.light)
        saveFailure = model.saveFlight(flight, callsign: callsign, type: type, notes: notes)
    }
    private func closeForLater() {
        Haptics.impact(.light)
        model.keepFlightForLater(flight, callsign: callsign, type: type, notes: notes)
    }
    private func discard() { model.discardFlight() }
}
