import SwiftUI

/// The screens around recordings of engine sound (`EngineRecording`): that one is being made and whether it is of use, what
/// only the pilot knows about it, and the list to share or delete them. New ones come only from a test build
/// (`Features.engineRecorder`), but every build can share and delete what is there.

/// At the bottom of both engine screens in a build that can record: so that nobody is recorded without knowing it, nobody takes a
/// check for a test run, and a recording without usable sound is noticed while the airplane is still there.
struct EngineRecordingBar: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    @State private var saved: EngineRecording?

    /// As in `MagCheckSheet`: an iPad is an arm's length away.
    private static let isLarge = UIDevice.current.userInterfaceIdiom == .pad

    var body: some View {
        if let recorder = listener.recorder { bar(isRun: recorder.isOn, model.palette) }
    }

    private func bar(isRun: Bool, _ p: Palette) -> some View {
        let isRecording = listener.recordedSeconds != nil, sound = self.sound
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if isRun { Circle().fill(isRecording ? p.bad : p.border).frame(width: 10, height: 10) }
            VStack(alignment: .leading, spacing: 2) {
                Text(isRun ? text : "Not recorded. The test runs are in Settings, Aircraft, Engine test.")
                    .font((Self.isLarge ? Font.body.weight(.semibold) : .dsLabelBold).monospacedDigit())
                    .foregroundStyle(isRecording || kept != nil || !isRun ? p.text : p.warn)
                if let sound {
                    Text(sound.text).font(Self.isLarge ? .body : .dsLabel).foregroundStyle(sound.isGood ? p.text : p.warn)
                        .accessibilityIdentifier("engine-recording-sound")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(p.surface)
        .overlay(alignment: .top) { Rectangle().fill(p.border).frame(height: 0.5) }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)     // it cannot scroll, and the buttons above it need the room
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("engine-recording-bar")
        // Not at the start: what was recorded before this screen was opened says nothing about it.
        .onChange(of: isRecording) { _, now in
            saved = now ? nil : listener.recorder?.last.flatMap(EngineRecording.init)
        }
    }

    private var text: String {
        if let s = listener.recordedSeconds { return "Recording \(EngineRecordingWords.clock(s)), with all voices in the cabin" }
        if let why = listener.recorderProblem { return why }
        return kept.map { "Saved, \(EngineRecordingWords.clock(Int($0.seconds)))." } ?? "Not recording."
    }

    /// While the microphone is kept off, the pilot has to know that nothing is recorded, whatever was saved before.
    private var kept: EngineRecording? {
        switch listener.status {
        case .paused, .unavailable: return nil
        default: return saved
        }
    }

    private var sound: (text: String, isGood: Bool)? {
        if listener.recordedSeconds != nil { return listener.recordedSound.map { (EngineRecordingWords.live($0), $0 == .good) } }
        return kept.flatMap(EngineRecordingWords.sound)
    }
}

/// Under the result of a mag check. Whether the RPM is right is the first thing that the test has to show, and right now the
/// tach still shows it. A wrong RPM is wrong by a quarter at least, so a glance is enough.
struct EngineTachQuestion: View {
    @EnvironmentObject var model: AppModel
    /// The recording that the result is from.
    let folder: URL
    /// As the result shows it.
    let both: String
    @State private var answer: Bool?
    @State private var isFailed = false

    var body: some View {
        let p = model.palette
        Card(title: "For the test") {
            VStack(alignment: .leading, spacing: 10) {
                Text("BOTH was \(both). Does your tach show about that now?").font(.callout.weight(.semibold)).foregroundStyle(p.text)
                HStack(spacing: 12) {
                    button("Yes", true, p)
                    button("No", false, p)
                }
                Text(isFailed ? "The answer could not be saved." : answer == false
                     ? "Noted. Once the engine is off, write down what it showed: Aircraft, Engine test, Recordings, Notes."
                     : "The other questions wait until the engine is off: Aircraft, Engine test, Recordings, Notes.")
                    .font(.dsLabel).foregroundStyle(isFailed ? p.warn : p.text)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { answer = EngineRecording(folder)?.notes.tachAgrees }
    }

    private func button(_ title: String, _ value: Bool, _ p: Palette) -> some View {
        Button {
            guard let r = EngineRecording(folder) else { isFailed = true; return }
            var n = r.notes
            n.tachAgrees = value
            isFailed = !r.save(n)
            if !isFailed { answer = value }
        } label: {
            Text(title).font(.title3.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 56)
                .background(answer == value ? p.accentMuted : p.surfaceAlt).foregroundStyle(answer == value ? p.accent : p.text)
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(answer == value ? p.accent : p.border, lineWidth: DS.Stroke.control))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .accessibilityAddTraits(answer == value ? .isSelected : [])
        .accessibilityIdentifier("engine-tach-\(title.lowercased())")
    }
}

/// What only the pilot knows about a recording. For after the engine is off.
struct EngineRecordingNotesSheet: View {
    typealias Notes = EngineRecording.Notes
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let recording: EngineRecording
    @State private var notes = Notes()
    @State private var tach = ""
    @State private var isFailed = false

    private var isMagCheck: Bool { recording.header.kind == .magCheck }
    private var isFlight: Bool { recording.header.kind == .flight }

    var body: some View {
        let p = model.palette
        NavigationStack {
            Form {
                Section("Where was the device?") {
                    Picker("Where was the device?", selection: $notes.place) {
                        ForEach(Notes.Place.allCases, id: \.self) { Text(EngineRecordingWords.place($0)).tag(Notes.Place?.some($0)) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
                if recording.isTwin {
                    Section("Which engine was it?") {
                        segments("Engine", $notes.engine, Notes.Engine.allCases) { $0 == .left ? "Left" : $0 == .right ? "Right" : "Both" }
                    }
                }
                if isFlight {
                    Section("Did the engine run rough in this flight?") {
                        segments("Rough", $notes.rough, [Notes.Rough.no, .both]) { $0 == .no ? "No" : "Yes" }
                    }
                } else {
                    Section(EngineRecordingWords.tachQuestion(recording)) {
                        segments("Tach", $notes.tachAgrees, [true, false]) { $0 ? "Yes" : "No" }
                        if notes.tachAgrees == false && isMagCheck {
                            TextField("What did it show on BOTH?", text: $tach).keyboardType(.numberPad).accessibilityIdentifier("engine-note-tach")
                        } else if notes.tachAgrees == false {
                            Text("Write below what each of them showed: for example 2000 in the app and 1000 on the tach.").font(.dsLabel)
                        }
                    }
                }
                if isMagCheck {
                    Section("Was the switch where you tapped, every time?") {
                        segments("Switch", $notes.switchFollowed, Notes.Answer.allCases) { $0 == .yes ? "Yes" : $0 == .no ? "No" : "Not sure" }
                    }
                    Section("Did the engine feel rough to you?") {
                        segments("Rough", $notes.rough, Notes.Rough.allCases) {
                            $0 == .no ? "No" : $0 == .left ? "On LEFT" : $0 == .right ? "On RIGHT" : "Both mags"
                        }
                    }
                }
                Section {
                    TextField("Anything else", text: $notes.text, axis: .vertical).lineLimit(3...10).accessibilityIdentifier("engine-note-text")
                } footer: {
                    Text(isFlight ? "When it ran rough, and what the gauges showed. Anything else that changed the sound: a vent, a window, an open door."
                         : "Wind, windows and doors, a radio call, a plug that is known to foul, the throttle moved.")
                }
                if isFailed { Text("The notes could not be saved.").foregroundStyle(p.warn) }
            }
            .navigationTitle("Notes").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).accessibilityIdentifier("engine-note-save") }
            }
        }
        .tint(p.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .pageSheet()
        // Only here is written down what the pilot saw, so a touch beside the page must not throw it away.
        .interactiveDismissDisabled(notes != recording.notes || tach != Self.tachText(recording.notes))
        .onAppear { notes = recording.notes; tach = Self.tachText(notes) }
    }

    private static func tachText(_ n: Notes) -> String { n.tachBoth.map(String.init) ?? "" }

    private func segments<V: Hashable>(_ name: String, _ value: Binding<V?>, _ all: [V], _ title: @escaping (V) -> String) -> some View {
        Picker(name, selection: value) { ForEach(all, id: \.self) { Text(title($0)).tag(V?.some($0)) } }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityIdentifier("engine-note-\(name.lowercased())")
    }

    private func save() {
        notes.tachBoth = notes.tachAgrees == false ? EngineRecordingWords.number(tach) : nil
        isFailed = !recording.save(notes)
        if !isFailed { dismiss() }
    }
}

/// The way to the list of recordings.
struct EngineRecordingsCard: View {
    @EnvironmentObject var model: AppModel
    let list: EngineRecordingList
    /// The list was open: some of them may be gone, or have notes now.
    let changed: () -> Void
    @State private var isOpen = false

    var body: some View {
        let p = model.palette
        Card(title: Features.engineRecorder ? "Recordings" : "Engine recordings") {
            VStack(alignment: .leading, spacing: 10) {
                Button { Haptics.impact(.light); isOpen = true } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(list.isAnything || !list.hasFlights ? EngineRecordingWords.count(list.all) : EngineRecordingWords.onlyFlights)
                                .font(.callout.weight(.semibold))
                            if list.all.isEmpty && !list.problems.isEmpty {
                                Text("The list says why nothing was recorded.").font(.dsLabel).foregroundStyle(p.text)
                            }
                            if let open = EngineRecordingWords.withoutNotes(list.all) { Text(open).font(.dsLabel).foregroundStyle(p.text) }
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plainHaptic).foregroundStyle(list.isEmpty ? p.textDim : p.accent)
                .disabled(list.isEmpty)
                .accessibilityIdentifier("engine-recordings-open")
                Text(EngineRecordingWords.about(list)).font(.dsLabel).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(isPresented: $isOpen, onDismiss: changed) { EngineRecordingsSheet().showsEngineBanner().environmentObject(model) }
    }
}

/// All recordings: share, note, delete.
struct EngineRecordingsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var list = EngineRecordingList()
    @State private var noting: EngineRecording?
    @State private var deleting: EngineRecording?
    @State private var isDeletingAll = false
    @State private var isZipping = false
    @State private var problem: String?
    @State private var shared: Shared?

    private struct Shared: Identifiable { let id = UUID(); let file: URL }
    private static let shownProblems = 20

    var body: some View {
        let p = model.palette
        NavigationStack {
            List {
                if let problem { Text(problem).font(.callout).foregroundStyle(p.warn) }
                ForEach(list.all) { row($0, p) }
                if list.all.isEmpty { Text(list.hasFlights ? EngineRecordingWords.onlyFlights + "." : "No recordings yet.").foregroundStyle(p.textDim) }
                if !list.problems.isEmpty {
                    Section("Not recorded") {
                        ForEach(Array(list.problems.prefix(Self.shownProblems).enumerated()), id: \.offset) { Text(EngineRecordingWords.problem($1)).font(.dsLabel).foregroundStyle(p.text) }
                    }
                }
                if !list.isEmpty {          // far from "Share all"
                    Button("Delete all…", role: .destructive) { isDeletingAll = true }.accessibilityIdentifier("engine-recordings-delete-all")
                }
            }
            .overlay { if isZipping { ProgressView("Making a zip file…").padding(20).background(.regularMaterial, in: .rect(cornerRadius: DS.Radius.r4)) } }
            .disabled(isZipping)
            .navigationTitle("Recordings").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Share all") { share(EngineRecordingList.directory) }.disabled(!list.isAnything || isZipping)
                        .accessibilityIdentifier("engine-recordings-share-all")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert(EngineRecordingWords.deleteAll(list).question, isPresented: $isDeletingAll) {
                Button("Delete all", role: .destructive, action: deleteAll)
                Button("Cancel", role: .cancel) {}
            } message: { Text(EngineRecordingWords.deleteAll(list).text) }
            .alert("Delete this recording?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { r in
                Button("Delete", role: .destructive) { delete(r) }
                Button("Cancel", role: .cancel) {}
            } message: { r in Text("\(r.title), \(EngineRecordingWords.line(r)). It is gone for good, with its notes.") }
        }
        .tint(p.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .pageSheet()
        .onAppear(perform: load)
        .sheet(item: $noting, onDismiss: load) { EngineRecordingNotesSheet(recording: $0).showsEngineBanner().environmentObject(model) }
        .sheet(item: $shared) { ActivityShareView(items: [$0.file]) }
        .accessibilityIdentifier("engine-recordings")
    }

    private func row(_ r: EngineRecording, _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(r.title + ", " + r.header.started.formatted(date: .abbreviated, time: .shortened)).font(.callout.weight(.semibold)).foregroundStyle(p.text)
            Text(EngineRecordingWords.line(r)).font(.dsLabel).foregroundStyle(p.textDim)
            if let sound = EngineRecordingWords.sound(r) {
                Text(sound.text).font(.dsLabel).foregroundStyle(sound.isGood ? p.text : p.warn)
            } else {
                Text("The app was closed in the middle of it. What is there can still be used.").font(.dsLabel).foregroundStyle(p.text)
            }
            if let verdict = r.result?.verdict { Text("Result: " + verdict).font(.dsLabel).foregroundStyle(p.text) }
            Text(EngineRecordingWords.notes(r) ?? "No notes yet.").font(.dsLabel).foregroundStyle(r.notes.isEmpty ? p.textDim : p.text)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { useButtons(r, p); Spacer(minLength: 0); deleteButton(r, p) }
                VStack(alignment: .leading, spacing: 0) { useButtons(r, p); deleteButton(r, p) }          // for large text
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func useButtons(_ r: EngineRecording, _ p: Palette) -> some View {
        button("Notes", "pencil", p.accent) { noting = r }
        button("Share", "square.and.arrow.up", p.accent) { share(r.folder) }
    }

    private func deleteButton(_ r: EngineRecording, _ p: Palette) -> some View { button("Delete", "trash", p.bad) { deleting = r } }

    private func button(_ title: String, _ symbol: String, _ color: Color, _ act: @escaping () -> Void) -> some View {
        // Not a `Label`: in a list that one breaks its word, or leaves it out, rather than say that it does not fit.
        Button(action: act) {
            HStack(spacing: 10) { Image(systemName: symbol).accessibilityHidden(true); Text(title) }
                .fixedSize().font(.dsLabelBold).frame(minHeight: 44).contentShape(Rectangle())
        }
            .buttonStyle(.plainHaptic).foregroundStyle(color)
    }

    private func load() { list = .now() }

    private func delete(_ r: EngineRecording) {
        do { try FileManager.default.removeItem(at: r.folder) } catch { problem = "\(r.title) could not be deleted." }
        EngineRecording.deleteZip()     // it can hold the same sound
        load()
    }

    private func deleteAll() {
        if !EngineRecordingList.deleteAllNow() { problem = "Not everything could be deleted." }
        EngineRecording.deleteZip()
        load()
    }

    private func share(_ folder: URL) {
        guard !isZipping else { return }
        isZipping = true
        problem = nil
        Task {
            let zipped = await Task.detached { try? EngineRecording.zip(folder) }.value
            isZipping = false
            if let zipped { shared = Shared(file: zipped) } else { problem = "The zip file could not be made. Is there enough free space?" }
        }
    }
}

extension View {
    /// On an iPad a sheet is as large as a phone, and a form then hides its last questions. This makes it as large as a page.
    @ViewBuilder
    func pageSheet() -> some View {
        if #available(iOS 18.0, *) { presentationSizing(.page) } else { self }
    }
}

@MainActor
extension EngineRecordingList {
    /// A build without a recorder still has the recordings of the test build before it.
    static var directory: URL { EngineListener.shared.recorder?.directory ?? EngineRecorder.directory }
    private static var recording: URL? { EngineListener.shared.recorder?.folder }
    private static var flight: URL? { EngineListener.shared.flight.log?.folder }
    static func now() -> EngineRecordingList {
        var list = EngineRecordingList(in: directory, except: recording, flight)
        list.hasFlights = !Features.engineInFlightListening && !EngineFlightStore().isEmpty
        return list
    }
    static func deleteAllNow() -> Bool {
        deleteAll(in: directory, flights: Features.engineInFlightListening ? nil : EngineFlightStore(), except: recording, flight)
    }
}

enum EngineRecordingWords {
    /// "0:42", "1:02:03"
    static func clock(_ seconds: Int) -> String {
        let h = seconds / 3_600, m = seconds / 60 % 60, s = String(format: "%02d", seconds % 60)
        return h > 0 ? "\(h):" + String(format: "%02d", m) + ":" + s : "\(m):" + s
    }

    /// "1,800", "1800 RPM" and "1800 " are 1800: the number pad of an iPad has more than digits, and what was typed must not get lost.
    static func number(_ text: String) -> Int? { Int(text.filter { $0.isASCII && $0.isNumber }) }

    static func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

    static func line(_ r: EngineRecording) -> String {
        let run = r.header.about["run"]
        let what = run.flatMap(EngineTestRun.init)?.title ?? run ?? (r.header.kind == .flight ? "numbers of a flight, no sound" : r.header.kind.rawValue)
        return [what, clock(Int(r.seconds)), size(r.bytes)].joined(separator: ", ")
    }

    static let onlyFlights = "No recordings, only notes about flights"

    /// On the card: what a test build records, and in any other build what such a one has left here.
    static func about(_ list: EngineRecordingList, records: Bool = Features.engineRecorder, listens: Bool = Features.engineInFlightListening) -> String {
        if records {
            return "Only the runs above are recorded, with all voices in the cabin. Ask everyone on board first. A recording stays on this device "
                + "until you share or delete it, and takes about 6 MB a minute. It is in no backup, so share it before you delete Obelisk. "
                + "What you share also has the tail number, the time and your notes."
                + (listens ? " Listening in flight adds a file for each flight: numbers about the engine, altitude and speed, and no sound." : "")
        }
        guard list.isAnything || !list.hasFlights else { return "A test version of Obelisk noted them. This version does not listen in flight. You can delete them here." }
        return "From a test version of Obelisk. This version does not record. Share or delete them here."
            + (list.hasFlights ? " \u{201C}Delete all\u{201D} also deletes what that version noted about your flights." : "")
    }

    /// What "Delete all" asks. Only recordings can be shared: what was noted about flights cannot.
    static func deleteAll(_ list: EngineRecordingList) -> (question: String, text: String) {
        let n = list.all.count
        guard list.isAnything || !list.hasFlights else { return ("Delete the notes about your flights?", "They are gone for good then.") }
        return (n > 1 ? "Delete all \(n) recordings?" : n == 1 ? "Delete the only recording?" : list.problems.isEmpty ? "Delete what is left?" : "Delete this list?",
                "What you delete is gone for good, with its notes. Share it first if it is still needed."
                    + (list.hasFlights ? " What was noted about your flights goes too. That cannot be shared." : ""))
    }

    static func count(_ all: [EngineRecording]) -> String {
        guard !all.isEmpty else { return "No recordings yet" }
        return "\(all.count) recording\(all.count == 1 ? "" : "s"), " + size(all.reduce(0) { $0 + $1.bytes })
    }

    /// A line of `problems.txt`, with its time as the pilot's clock showed it.
    static func problem(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let time = try? Date(String(parts[0]), strategy: .iso8601) else { return line }
        return time.formatted(date: .abbreviated, time: .shortened) + ", " + parts[1]
    }

    /// Where the device was is what most recordings differ in. Nothing else in them says it, and nobody knows it a week later:
    /// the answer to the tach question under a result is not enough.
    static func needsNotes(_ r: EngineRecording) -> Bool { r.notes.place == nil || (r.isTwin && r.notes.engine == nil) }

    static func withoutNotes(_ all: [EngineRecording]) -> String? {
        let n = all.filter(needsNotes).count
        return n == 0 ? nil : "\(n) still need\(n == 1 ? "s" : "") notes. Add them once the engine is off."
    }

    // MARK: is the sound of use?

    /// While it is recorded.
    static func live(_ v: EngineRecording.Quality.Verdict) -> String {
        switch v {
        case .good: return "The sound level is good."
        case .tooLoud: return "Too loud here. Move the device away from the noise."
        case .quiet: return "Very quiet. Is the microphone covered?"
        case .silent: return "No sound is coming from the microphone."
        }
    }

    /// Afterward: the pilot can still record again.
    static func quality(_ q: EngineRecording.Quality) -> String {
        switch q.verdict {
        case .good:
            return isGood(q) ? "Good sound. The engine was heard in \(q.heard) of \(q.windows) readings."
                : "The sound level is good, but an engine was heard in only \(q.heard) of \(q.windows) readings. If it was running, check the engine details."
        case .tooLoud: return "Too loud in \(q.tooLoud) of \(q.windows) readings. Move the device away from the noise and record it again."
        case .quiet: return "Very quiet. If the engine was running, the microphone was covered: record it again."
        case .silent: return "Silent: no sound came from the microphone. Restart the app and record it again."
        }
    }

    static func isGood(_ q: EngineRecording.Quality) -> Bool { q.verdict == .good && 2 * q.heard >= q.windows }

    /// The same for one recording, by what its run is there for. nil: the app was closed in the middle of it.
    static func sound(_ r: EngineRecording) -> (text: String, isGood: Bool)? {
        guard let q = r.quality else { return nil }
        if r.header.kind == .flight { return ("The engine was heard in \(q.heard) of \(q.windows) looks at the sound.", q.heard * 2 >= q.windows) }
        guard let run = r.header.about["run"].flatMap(EngineTestRun.init), !run.needsEngine else { return (quality(q), isGood(q)) }
        return run.soundProblem(q).map { ($0, false) } ?? ("The sound was recorded.", true)
    }

    // MARK: notes

    static func place(_ p: EngineRecording.Notes.Place) -> String {
        switch p {
        case .lap: return "Lap or kneeboard"
        case .mount: return "Mount, on the yoke or the window"
        case .seat: return "Seat or floor"
        case .glareshield: return "Glareshield"
        case .other: return "Somewhere else"
        }
    }

    static func tachQuestion(_ r: EngineRecording) -> String {
        guard r.header.kind == .magCheck else { return "Did the RPM on the screen follow your tach?" }
        guard let both = r.askedBoth else { return "Did your tach show the RPM that the app read?" }
        return "BOTH was \(MagCheckWords.engineRPM(Double(both), r.header.powerplant.gearRatio)). Did your tach show about that?"
    }

    static func notes(_ r: EngineRecording) -> String? {
        let n = r.notes
        guard !n.isEmpty else { return nil }
        let tach = n.tachAgrees.map { $0 ? "Tach agrees" : n.tachBoth.map { "Tach showed \($0)" } ?? "Tach does not agree" }
        let turned = n.switchFollowed.map { $0 == .yes ? "Switch as tapped" : $0 == .no ? "Switch not as tapped" : "Not sure about the switch" }
        let rough = n.rough.map { $0 == .no ? "Not rough" : r.header.kind == .flight ? "Rough" : $0 == .left ? "Rough on LEFT" : $0 == .right ? "Rough on RIGHT" : "Rough on both mags" }
        let engine = n.engine.map { $0 == .left ? "Left engine" : $0 == .right ? "Right engine" : "Both engines" } ?? "Which engine: not noted yet"
        return [n.place.map(place) ?? "Place: not noted yet", r.isTwin ? engine : nil, tach, turned, rough, n.text.isEmpty ? nil : n.text]
            .compactMap { $0 }.joined(separator: ". ")
    }
}
