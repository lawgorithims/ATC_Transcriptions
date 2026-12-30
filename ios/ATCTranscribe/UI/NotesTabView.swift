import SwiftUI
#if canImport(PencilKit)
import PencilKit
#endif

/// The "Notes" bottom tab (far right): hand-write notes with a finger or Apple Pencil and keep them in a
/// library. Two modes — a thumbnail LIBRARY of saved notes, and an EDITOR (a full-page PencilKit canvas
/// with the system tool palette). Content renders only while the tab is selected (opacity switch in
/// RootTabView) so the canvas/tool-picker cost nothing behind the map.
struct NotesTabView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var notes: NotesStore

    @Environment(\.scenePhase) private var scenePhase
    @State private var editing: EditingNote?
    #if canImport(PencilKit)
    @State private var drawing = PKDrawing()
    #endif
    @State private var confirmDelete: Note?
    @State private var dirty = false            // the canvas was actually modified this session
    @State private var edits = 0               // counts strokes, so a pause in writing can be noticed
    @State private var notSaved = false        // the last save of the open note failed
    @State private var confirmAbandon = false
    @State private var clearToken = 0           // bumped by the eraser so updateUIView actually wipes the canvas

    /// The note currently open in the editor (a fresh one, or an existing note being re-opened).
    struct EditingNote: Identifiable {
        let id: String
        let createdAt: Date
        var title: String
        var isNew: Bool                 // not in the library yet
        var savedTitle: String
        let startedNew: Bool            // began as a blank page in this session
        var inkUnreadable = false       // there is ink on disk that would not open

        enum Step: Equatable { case nothing, saveInk, saveTitle, delete }

        /// What saving has to do. `closing` is false for the saves made while the note stays open.
        func step(dirty: Bool, hasInk: Bool, closing: Bool) -> Step {
            if startedNew, !hasInk {            // never keep a new note with nothing on it
                return closing && !isNew ? .delete : .nothing
            }
            if isNew { return dirty || closing ? .saveInk : .nothing }
            // Only what the pilot changed. A blank page over ink that would not open is not a change.
            if dirty, hasInk || !inkUnreadable { return .saveInk }
            return title != savedTitle ? .saveTitle : .nothing
        }
    }

    var body: some View {
        Group {
            if model.selectedTab == .notes {
                content
            } else {
                Color.clear
            }
        }
        #if canImport(PencilKit)
        // The ink is only in memory while a note is open, and iOS may end the app in the background.
        .onChange(of: scenePhase) { _, phase in if phase != .active { keepOpenNote() } }
        .onChange(of: model.selectedTab) { old, _ in if old == .notes { keepOpenNote() } }
        // And a crash gives no warning, so a pause in writing saves too.
        .task(id: edits) {
            guard edits > 0 else { return }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled { keepOpenNote() }
        }
        #endif
    }

    @ViewBuilder private var content: some View {
        #if canImport(PencilKit)
        let p = model.palette
        ZStack {
            p.bg.ignoresSafeArea()
            if let note = editing {
                editor(note)
            } else {
                library
            }
        }
        .preferredColorScheme(model.theme.colorScheme)
        .confirmationDialog("Delete this note?", isPresented: deletePresented, presenting: confirmDelete) { note in
            Button("Delete", role: .destructive) {
                if notes.delete(note), editing?.id == note.id { editing = nil }
            }
        }
        .alert("Close without saving?", isPresented: $confirmAbandon) {
            Button("Discard changes", role: .destructive) { abandonEdit() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("What you wrote since the last save is lost.") }
        #else
        Text("Notes require PencilKit.").foregroundStyle(model.palette.textDim)
        #endif
    }

    // MARK: library

    #if canImport(PencilKit)
    private var library: some View {
        let p = model.palette
        return VStack(spacing: 0) {
            HStack {
                Text("Notes").font(.title2.weight(.bold)).foregroundStyle(p.text)
                Spacer()
                Button { newNote() } label: {
                    Label("New note", systemImage: "square.and.pencil")
                        .font(.dsHeadline)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Capsule().fill(p.accent)).foregroundStyle(.white)
                }
                .buttonStyle(.plainHaptic).accessibilityIdentifier("notes-new")
            }
            .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 10)
            Rectangle().fill(p.border).frame(height: 0.5)
            problemBar

            if notes.notes.isEmpty, notes.loadProblem != nil {
                Spacer()                        // not read is not the same as no notes
            } else if notes.notes.isEmpty {
                emptyLibrary
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 16)], spacing: 16) {
                        ForEach(notes.notes) { note in tile(note) }
                    }
                    .padding(18)
                }
            }
        }
    }

    private var problemBar: some View {
        StoreProblemBar(problems: [notes.loadProblem, notes.saveProblem], palette: model.palette) {
            notes.dismissProblems()
        }
    }

    private var emptyLibrary: some View {
        let p = model.palette
        return VStack(spacing: 12) {
            Image(systemName: "pencil.and.scribble").font(.system(size: 40)).foregroundStyle(p.textDim.opacity(0.7))
            Text("No notes yet.").foregroundStyle(p.textDim)
            Text("Tap “New note” to jot down a clearance, frequency, or a quick diagram with your finger or Apple Pencil.")
                .font(.dsLabel).foregroundStyle(p.textDim.opacity(0.85))
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(40)
    }

    private func tile(_ note: Note) -> some View {
        let p = model.palette
        return Button { openNote(note) } label: {
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if let thumb = notes.thumbnail(note.id) {
                        Image(uiImage: thumb).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle().fill(Color(uiColor: NotesTabView.paper))
                    }
                }
                .frame(height: 150).frame(maxWidth: .infinity).clipped()
                VStack(alignment: .leading, spacing: 2) {
                    Text(note.title).font(.dsHeadline).foregroundStyle(p.text).lineLimit(1)
                    Text(note.updatedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .background(p.surface)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r4))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r4).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plainHaptic)
        .accessibilityIdentifier("note-tile")
        .contextMenu {
            Button(role: .destructive) { confirmDelete = note } label: { Label("Delete", systemImage: "trash") }
        }
    }

    // MARK: editor

    private func editor(_ note: EditingNote) -> some View {
        let p = model.palette
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { cancelEdit() } label: {
                    Label("Library", systemImage: "chevron.left").font(.dsHeadline)
                }
                .buttonStyle(.plainHaptic).foregroundStyle(p.accent).accessibilityIdentifier("notes-back")
                TextField("Title", text: Binding(get: { editing?.title ?? "" },
                                                 set: { editing?.title = $0 }))
                    .textFieldStyle(.plain).font(.dsHeadline).foregroundStyle(p.text)
                    .frame(maxWidth: 320)
                Spacer()
                Button { clearCanvas() } label: { Image(systemName: "eraser.line.dashed") }
                    .buttonStyle(.plainHaptic).foregroundStyle(p.textDim).accessibilityIdentifier("notes-clear")
                if !note.isNew {
                    Button { confirmDelete = notes.notes.first { $0.id == note.id } } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plainHaptic).foregroundStyle(p.bad).accessibilityIdentifier("notes-delete")
                }
                Button { saveEdit() } label: {
                    Text("Done").font(.dsHeadline)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .background(Capsule().fill(p.accent)).foregroundStyle(.white)
                }
                .buttonStyle(.plainHaptic).accessibilityIdentifier("notes-done")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(p.surface)
            Rectangle().fill(p.border).frame(height: 0.5)
            problemBar
            if note.inkUnreadable {
                Text("This note's drawing could not be read. If you write here, the original file is kept on this device.")
                    .font(.dsLabel).foregroundStyle(p.warn).padding(10)
            }
            if notSaved {
                Button("Close without saving") { confirmAbandon = true }
                    .font(.dsLabelBold).buttonStyle(.plainHaptic).foregroundStyle(p.bad).padding(10)
                    .accessibilityIdentifier("notes-abandon")
            }

            // BLACK page behind the transparent ink canvas — a white page in the dark cockpit UI made
            // PencilKit's dynamic ink render white-on-white (invisible). Black page + white default pen.
            NoteCanvas(drawing: $drawing, clearToken: clearToken, onEdited: { dirty = true; edits += 1 })
                .background(Color(uiColor: NotesTabView.paper))
                .id(note.id)                                  // rebuild the canvas when switching notes
                .accessibilityIdentifier("note-canvas")
        }
    }

    // MARK: actions

    private func newNote() {
        drawing = PKDrawing(); dirty = false; notSaved = false; clearToken = 0
        editing = EditingNote(id: NotesStore.newID(), createdAt: Date(), title: "", isNew: true,
                              savedTitle: "", startedNew: true)
    }

    private func openNote(_ note: Note) {
        let ink = notes.drawingData(note.id).flatMap { try? PKDrawing(data: $0) }
        drawing = ink ?? PKDrawing()
        dirty = false; notSaved = false; clearToken = 0
        editing = EditingNote(id: note.id, createdAt: note.createdAt, title: note.title, isNew: false,
                              savedTitle: note.title, startedNew: false, inkUnreadable: ink == nil)
    }

    private func clearCanvas() { drawing = PKDrawing(); dirty = true; edits += 1; clearToken += 1 }

    private func cancelEdit() { saveEdit() }   // `EditingNote.step` guards both empty-new and unmodified-existing

    /// Close the note, but only once what was written is on disk.
    private func saveEdit() {
        guard store(closing: true) else { notSaved = true; return }
        notSaved = false; editing = nil
    }

    /// Save the open note and leave it open.
    private func keepOpenNote() {
        guard editing != nil else { return }
        notSaved = !store(closing: false)
    }

    private func abandonEdit() {
        if let note = editing, note.isNew { notes.discardUnlisted(note.id) }
        notSaved = false; editing = nil
    }

    /// False when something the pilot wrote is not on disk.
    private func store(closing: Bool) -> Bool {
        guard var note = editing else { return true }
        // `createdAt` as a floor: a clock set back must not date a change before the note.
        let now = max(Date(), note.createdAt)
        switch note.step(dirty: dirty, hasInk: !drawing.strokes.isEmpty, closing: closing) {
        case .nothing:
            return true
        case .delete:
            return notes.notes.first { $0.id == note.id }.map { notes.delete($0) } ?? true
        case .saveTitle:
            guard notes.rename(note.id, title: note.title, now: now) else { return false }
        case .saveInk:
            if note.inkUnreadable {
                guard notes.keepUnreadableInk(note.id) else { return false }
                note.inkUnreadable = false; editing = note       // moved: do not move the new ink next time
            }
            guard notes.save(id: note.id, title: note.title, drawing: drawing.dataRepresentation(),
                             thumbnail: Self.thumbnail(from: drawing).pngData(),
                             createdAt: note.createdAt, now: now) else { return false }
            dirty = false
        }
        note.isNew = false; note.savedTitle = note.title
        editing = note
        return true
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })
    }

    /// The note page colour — BLACK. A light page in the dark cockpit UI triggered PencilKit's dynamic
    /// ink adjustment (black ink drawn as white) → invisible strokes. Dark page + dark trait renders the
    /// ink exactly as picked (default pen: white).
    static let paper = UIColor.black

    /// A library thumbnail from a drawing: the ink's content box fit onto a page card (blank page when
    /// there are no strokes yet). Rendered under a DARK trait so PencilKit's dynamic ink colours match
    /// what the editor showed on the black page.
    static func thumbnail(from drawing: PKDrawing, target: CGSize = CGSize(width: 480, height: 340)) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { ctx in
            Self.paper.setFill(); ctx.fill(CGRect(origin: .zero, size: target))
            let content = drawing.bounds
            guard content.width > 1, content.height > 1 else { return }
            var ink = UIImage()
            UITraitCollection(userInterfaceStyle: .dark).performAsCurrent {
                ink = drawing.image(from: content, scale: 2)
            }
            let pad: CGFloat = 16
            let box = CGRect(origin: .zero, size: target).insetBy(dx: pad, dy: pad)
            let s = min(box.width / content.width, box.height / content.height, 3)
            let w = content.width * s, h = content.height * s
            ink.draw(in: CGRect(x: (target.width - w) / 2, y: (target.height - h) / 2, width: w, height: h))
        }
    }
    #endif
}

#if canImport(PencilKit)
/// A full-page PencilKit canvas with the system tool palette. Accepts finger AND pencil input
/// (`drawingPolicy = .anyInput`) so a Stratux-less iPad without a Pencil still works. The live drawing
/// is streamed back into the SwiftUI binding via the delegate so the editor can save it.
struct NoteCanvas: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    var clearToken: Int = 0                 // bump to WIPE the visible canvas (the eraser button)
    var onEdited: () -> Void = {}           // fired when the pilot actually changes the ink (dirty tracking)

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.drawingPolicy = .anyInput
        canvas.drawing = drawing
        canvas.delegate = context.coordinator
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.alwaysBounceVertical = false
        // Pin the DARK trait: the page behind the canvas is black, and PencilKit adjusts ink colours per
        // interface style — without this a "black" pen stroke could render invisibly on the black page.
        canvas.overrideUserInterfaceStyle = .dark
        canvas.tool = PKInkingTool(.pen, color: .white, width: 5)   // white default pen on the black page
        context.coordinator.lastClearToken = clearToken
        let picker = context.coordinator.toolPicker
        picker.setVisible(true, forFirstResponder: canvas)
        picker.addObserver(canvas)
        DispatchQueue.main.async { canvas.becomeFirstResponder() }   // required for the palette to appear
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        // The canvas owns the live drawing (the binding is written FROM it; `.id(note.id)` rebuilds on a
        // note switch). The ONE state->canvas push we honour is an explicit eraser wipe, tracked by a token
        // so a generic re-render can't clobber in-progress ink.
        if clearToken != context.coordinator.lastClearToken {
            context.coordinator.lastClearToken = clearToken
            canvas.drawing = PKDrawing()
        }
    }

    /// The palette is a SYSTEM overlay keyed to the canvas responder — it does not go away with the
    /// view. Without this teardown, closing the editor (Done/Library, or leaving the tab) left the
    /// tool palette floating over the bottom tab bar, swallowing its taps until an app restart.
    static func dismantleUIView(_ canvas: PKCanvasView, coordinator: Coordinator) {
        coordinator.toolPicker.setVisible(false, forFirstResponder: canvas)
        coordinator.toolPicker.removeObserver(canvas)
        canvas.resignFirstResponder()
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        let parent: NoteCanvas
        let toolPicker = PKToolPicker()
        var lastClearToken = 0
        init(_ parent: NoteCanvas) { self.parent = parent }
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            parent.drawing = canvasView.drawing
            parent.onEdited()
        }
    }
}
#endif
