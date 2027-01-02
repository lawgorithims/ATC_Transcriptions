import AVFoundation
import SwiftUI

/// For trying the engine listener on a real airplane: is the device ready, which airplane, the runs of the day in order, and
/// what was recorded. Only in a test build (`Features.engineRecorder`), pushed from the Aircraft page or in `EngineTestSheet`.
///
/// It does not observe the listener, which publishes several times a second while a run is open on top of this page.
struct EngineTestView: View {
    /// To try the runs at home, with the practice page on a computer (`Tools/engine_practice`). It is in no hangar, so nobody has to
    /// add it, or delete it before the flight.
    static let practice = AircraftProfile(callsign: "PRACTICE", type: "Practice engine", powerplant: PowerplantSpec())

    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var phase
    @State private var ready = EngineReadyCheck()
    @State private var recordings = EngineRecordingList()
    @State private var chosen: AircraftProfile.ID?
    @State private var open: Open?
    @State private var editing: AircraftProfile?
    @AppStorage(EngineSafetyPage.key) private var isSafetyRead = false
    @AppStorage(EngineSafetyPage.dieselKey) private var isDieselSafetyRead = false

    /// What covers this page.
    private enum Open: Identifiable {
        case safety(AircraftProfile), run(EngineTestRun, AircraftProfile)
        var id: String {
            switch self {
            case .safety: return "safety"
            case .run(let run, let a): return run.id + a.id.uuidString
            }
        }
    }

    /// Also those without engine details: somebody who does not find the airplane in the list would take another one.
    static func airplanes(_ hangar: [AircraftProfile]) -> [AircraftProfile] { hangar.filter { $0.isRotorcraft != true } + [practice] }

    /// The one that the pilot chose here, or the filed one, or the only one. Never a guess between two: with another engine's numbers
    /// every reading is wrong.
    static func airplane(chosen: AircraftProfile.ID?, filed: AircraftProfile?, hangar: [AircraftProfile]) -> AircraftProfile? {
        let all = airplanes(hangar)
        return all.first { $0.id == chosen } ?? all.first { $0.id == filed?.id } ?? (all.count == 2 ? all[0] : nil)
    }

    private var airplane: AircraftProfile? { Self.airplane(chosen: chosen, filed: model.selectedAircraft, hangar: model.aircraftProfiles) }

    var body: some View {
        let p = model.palette, a = airplane
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Test version. Your tach and your POH decide.")
                    .font(.headline).foregroundStyle(p.warn).accessibilityIdentifier("engine-test-warning")
                Card(title: "This device") { device(p) }
                Card(title: "Airplane") { choice(a, p) }
                if let a, a.powerplant?.isValid == true { Card(title: "In this order") { runs(a, p) } }
                EngineRecordingsCard(list: recordings, changed: refresh)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(16).frame(maxWidth: 760).frame(maxWidth: .infinity)
        }
        .background(p.bg)
        .navigationTitle("Engine test").navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("engine-test")
        .onAppear(perform: refresh)
        .onChange(of: phase) { _, now in if now == .active { refresh() } }
        .onChange(of: open?.id) { _, now in model.isEngineScreenOpen = now != nil }
        .fullScreenCover(item: $open, onDismiss: closed) { o in
            Group {
                switch o {
                case .safety(let a): EngineSafetyPage(hasMags: a.powerplant?.hasMags ?? true) { open = nil }
                case .run(let run, let a): EngineTestRunScreen(run: run, aircraft: a)
                }
            }
            .environmentObject(model)
            .tint(model.palette.accent).preferredColorScheme(model.theme.colorScheme)
        }
        // Not filed on saving: a corrected number must not change the flight plan.
        .sheet(item: $editing) { AircraftSheet(profile: $0, filesOnSave: false).showsEngineBanner().environmentObject(model) }
    }

    /// SwiftUI can tell this page that the run is closed before it tells the engine screen, and the recording ends with that.
    private func closed() {
        let listener = EngineListener.shared
        listener.endMagCheck()
        listener.endWatching()
        listener.recorder?.run = nil            // also when the run never opened its screen
        listener.isPageOpen = false
        refresh()
    }

    private func refresh() {
        ready = .now()
        recordings = .now()
    }

    private func device(_ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                if ready.problems.isEmpty { Text(ready.line).foregroundStyle(p.text) }
                ForEach(ready.problems, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").font(.body.weight(.semibold)).foregroundStyle(p.warn) }
            }
            .accessibilityElement(children: .combine).accessibilityIdentifier("engine-test-device")
            // iOS asks only once. Better here than with the engine running.
            if ready.microphone == .undetermined {
                fix("Allow the microphone", "engine-test-microphone") {
                    Task {
                        _ = await AVAudioApplication.requestRecordPermission()
                        refresh()
                    }
                }
            } else {
                MicrophoneSettingsButton(id: "engine-test-microphone")
            }
            if model.theme != .day {
                Text("The dark screen is hard to read in the sun.").foregroundStyle(p.text)
                fix("Use the Day theme", "engine-test-day") { model.theme = .day }
            }
        }
    }

    private func fix(_ title: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).font(.body.weight(.semibold)).frame(minHeight: 44).accessibilityIdentifier(id)
    }

    private func choice(_ a: AircraftProfile?, _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Which airplane?", selection: Binding(get: { a?.id }, set: { chosen = $0 })) {
                if a == nil { Text("Which airplane?").tag(AircraftProfile.ID?.none) }
                ForEach(Self.airplanes(model.aircraftProfiles)) { Text($0.displayLine).tag(AircraftProfile.ID?.some($0.id)) }
            }
            .pickerStyle(.menu).labelsHidden().accessibilityIdentifier("engine-test-choose")
            if let a {
                let name = a.callsign.isEmpty ? a.type : a.callsign
                if let s = a.powerplant, s.isValid {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name).font(.title2.weight(.semibold))
                            Text(EngineTestRun.summary(s))
                            Text(a.id == Self.practice.id ? "Only for trying it at home, with the practice page on a computer."
                                 : "With a wrong number here, every reading is wrong.").font(.subheadline)
                        }
                        .foregroundStyle(p.text)
                        Spacer()
                        if a.id != Self.practice.id { fix("Edit", "engine-test-edit") { editing = a } }
                    }
                } else {
                    Text("\(name) has no engine details yet. The listener finds RPM from them.").foregroundStyle(p.text)
                    fix("Add them", "engine-test-edit") { editing = a }
                }
            }
            if Self.airplanes(model.aircraftProfiles).count == 1 {
                Text("Your airplane is not in Obelisk yet.").foregroundStyle(p.text)
                fix("Add it", "engine-test-add") { editing = AircraftProfile() }
            }
        }
    }

    private func runs(_ a: AircraftProfile, _ p: Palette) -> some View {
        let hasMags = a.powerplant?.hasMags ?? true
        return VStack(spacing: 0) {
            row(.home, a, p)
            Divider()
            row(EngineSafetyPage.title, "2 minutes. Read it while the engine is off.", isSafetyRead || (isDieselSafetyRead && !hasMags) ? .done("Read") : .open,
                "engine-run-safety", p) { open = .safety(a) }
            ForEach(EngineTestRun.atTheAirplane(a.powerplant ?? PowerplantSpec())) { run in
                Divider()
                row(run, a, p)
            }
        }
    }

    private func row(_ run: EngineTestRun, _ a: AircraftProfile, _ p: Palette) -> some View {
        row(run.title, run.duration, run.state(recordings.all, of: a), "engine-run-\(run.rawValue.prefix(1))", p) { open = .run(run, a) }
    }

    private func row(_ title: String, _ duration: String, _ state: EngineTestRun.State, _ id: String, _ p: Palette, action: @escaping () -> Void) -> some View {
        let (symbol, color, note, value): (String, Color, String, String) = switch state {
        case .open: ("circle", p.textDim, duration, "not done")
        case .done(let what): ("checkmark.circle.fill", p.accent, what, "done")
        case .again(let why): ("exclamationmark.triangle", p.warn, why, "do it again")
        }
        return Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.title2).foregroundStyle(color).frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(p.text)
                    Text(note).font(.subheadline).foregroundStyle(value == "do it again" ? p.warn : p.text)
                }
                .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(p.textDim)
            }
            .frame(minHeight: 60).contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .accessibilityElement(children: .combine)
        .accessibilityValue(value)
        .accessibilityIdentifier(id)
    }
}

/// The same page from the flight-plan bar, full screen: with Done, and with the warnings that the covered map would show.
struct EngineTestSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            EngineTestView()
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { PageWarnings() }
        .tint(model.palette.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .onAppear { model.isEngineTestOpen = true }
        .onDisappear { model.isEngineTestOpen = false }
    }
}

/// One run: what to do and what has to come out of it, then the engine screen that records it. When nobody has read the safety
/// page yet, it comes before the first run with the engine on.
struct EngineTestRunScreen: View {
    let run: EngineTestRun, aircraft: AircraftProfile
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage(EngineSafetyPage.key) private var isSafetyRead = false
    @AppStorage(EngineSafetyPage.dieselKey) private var isDieselSafetyRead = false
    @State private var isRunning = false

    var body: some View {
        let s = aircraft.powerplant ?? PowerplantSpec()
        if isRunning {
            VStack(spacing: 0) {
                EngineRunReminder(text: run.reminder(s), gearRatio: run == .steady ? s.gearRatio : nil)
                if run.isMagCheck { MagCheckSheet(aircraft: aircraft) } else { EngineSoundSheet(aircraft: aircraft) }
            }
            // This clock also runs while the device sleeps: a forgotten run is not recorded again hours later.
            .task {
                try? await Task.sleep(for: .seconds(run.limit))
                if !Task.isCancelled { dismiss() }
            }
        } else if run.needsEngine && !(isSafetyRead || (isDieselSafetyRead && !s.hasMags)) {
            EngineSafetyPage(hasMags: s.hasMags) {}
        } else {
            EngineStepsPage(title: run.title, steps: run.steps(s), ending: run.ending, button: "Start",
                            airplane: (aircraft.callsign.isEmpty ? aircraft.type : aircraft.callsign) + ": " + EngineTestRun.summary(s),
                            note: "This run is recorded, with all voices in the cabin. Ask everyone on board first.") {
                EngineListener.shared.recorder?.run = run.rawValue      // before the screen opens the microphone
                isRunning = true
            }
            // The engine cools for a minute with this page open, and nobody unlocks a device while holding the brakes. But a page that was
            // forgotten lets the screen go dark. While the run is open, the listener keeps the screen on.
            .task(id: phase) {
                guard phase == .active else { return }
                EngineListener.shared.isPageOpen = true
                try? await Task.sleep(for: .seconds(600))
                if !Task.isCancelled { EngineListener.shared.isPageOpen = false }
            }
        }
    }
}

/// In the list it has its own row, before the first run with the engine: what it asks for has to be there before the drive.
struct EngineSafetyPage: View {
    static let key = "atc.engine.safetyRead"
    /// The one without a word about mags was read: that is enough for a diesel only.
    static let dieselKey = "atc.engine.safetyReadDiesel"
    static let title = "Before the engine starts"
    @AppStorage(EngineSafetyPage.key) private var isRead = false
    @AppStorage(EngineSafetyPage.dieselKey) private var isDieselRead = false
    let hasMags: Bool
    let done: () -> Void

    var body: some View {
        EngineStepsPage(title: EngineSafetyPage.title, steps: EngineTestRun.safety(hasMags: hasMags), ending: "", button: "I have read this") {
            if hasMags { isRead = true } else { isDieselRead = true }
            done()
        }
    }
}

/// Numbered sentences, and one button to go on.
private struct EngineStepsPage: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let title: String, steps: [String], ending: String, button: String
    /// For a run: whose numbers the steps and the readings use, and that it is recorded.
    var airplane: String?, note: String?
    let action: () -> Void
    /// This page replaces the one before it, with the button at the same place: the second tap of a double tap must not start a run.
    @State private var isArmed = false

    var body: some View {
        let p = model.palette
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(title).font(.largeTitle.weight(.semibold))
                    ForEach(Array(steps.enumerated()), id: \.offset) { i, step in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text("\(i + 1)").font(.title3.weight(.semibold).monospacedDigit()).foregroundStyle(p.accent).frame(width: 28, alignment: .trailing)
                            Text(step).font(.title3)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if !ending.isEmpty { Text(ending).font(.title3.weight(.semibold)).padding(.top, 4) }
                }
                .foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                .padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
            }
            VStack(spacing: 12) {
                if let airplane { Text(airplane).font(.body).foregroundStyle(p.text).multilineTextAlignment(.center).accessibilityIdentifier("engine-run-airplane") }
                if let note { Label(note, systemImage: "record.circle").font(.body.weight(.semibold)).foregroundStyle(p.text).accessibilityIdentifier("engine-run-recorded") }
                HStack(spacing: 12) {
                    Button { dismiss() } label: { big("Not now", isMain: false, p) }.accessibilityIdentifier("engine-run-cancel")
                    Button(action: action) { big(button, isMain: true, p) }.disabled(!isArmed).accessibilityIdentifier("engine-run-start")
                }
                .buttonStyle(.plainHaptic)
            }
            .fixedSize(horizontal: false, vertical: true).padding(16).frame(maxWidth: 760)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)         // nor can this scroll
        }
        .frame(maxWidth: .infinity).background(p.bg)
        .safeAreaInset(edge: .bottom, spacing: 0) { PageWarnings() }
        .task {
            try? await Task.sleep(for: .seconds(1))
            isArmed = true
        }
    }

    /// Large enough for a finger in a shaking airplane.
    private func big(_ title: String, isMain: Bool, _ p: Palette) -> some View {
        Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 64)
            .background(isMain ? p.accent : p.surfaceAlt).foregroundStyle(isMain ? p.bg : p.accent)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r4))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r4).stroke(p.accent, lineWidth: DS.Stroke.control))
            .contentShape(Rectangle())
    }
}

/// Above the engine screen while a run is recorded: the page with the steps is gone by then.
private struct EngineRunReminder: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    let text: String
    /// Not nil: with the RPM, large enough to compare it with the tach. The mag check shows it itself.
    let gearRatio: Double?

    var body: some View {
        let p = model.palette, f = listener.display
        VStack(alignment: .leading, spacing: 4) {
            if let gearRatio {
                Text(f.hasLock ? MagCheckWords.engineRPM(f.rpm, gearRatio) : "— RPM").font(.largeTitle.weight(.semibold).monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.5).accessibilityIdentifier("engine-run-rpm")
            }
            Text(text).font(.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("engine-run-reminder")
        }
        .foregroundStyle(p.text)
        .padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        .background(p.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(p.border).frame(height: 0.5) }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)     // it cannot scroll, and the engine screen below it needs the room
    }
}
