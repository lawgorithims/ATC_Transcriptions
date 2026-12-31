import AVFoundation
import SwiftUI

/// The run-up mag check, measured by ear. The pilot sets run-up RPM and goes BOTH, one mag, BOTH, the other
/// mag, BOTH: turns the switch, taps its button, and waits for the check mark (about 5 seconds). After the
/// last BOTH the result shows itself: each mag's drop from the BOTH before it, against Lycoming's limits
/// (SI 1132B: 175 RPM drop, 50 RPM difference), and how the mags sound. `MagCheckAssist` says what
/// happens when the tap and the switch do not come in that order, and `MagCheckGuide` what the pilot is told.
///
/// Advisory only. The tachometer and the POH limits decide; this is a second reading that also
/// hears what a tachometer cannot: one mag running rough with no extra RPM drop.
///
/// The microphone is open only until the result shows (see `ListenerPowerPolicy`). Always full screen: it is used at arm's length
/// in a shaking airplane, and a touch beside a sheet would throw the result away.
struct MagCheckSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var listener = EngineListener.shared
    @Environment(\.dismiss) private var dismiss
    let aircraft: AircraftProfile

    private static let top = "top"

    var body: some View {
        let p = model.palette
        NavigationStack {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 16) {
                        EngineGroundNote(onTheGround: listener.magSummary == nil ? "On the ground only. Do your normal mag check first, by tach and "
                            + "POH: they decide. This is a second opinion." : nil)
                        if isTwin { twinNote(p) }
                        if let s = listener.magSummary {
                            Card(title: "Result") { result(s, p) }
                            // Without a last BOTH the throttle is most often closed by now, and the tach shows that. The notes ask it later.
                            if s.isConfirmed, let folder = listener.recorder?.withResult {
                                EngineTachQuestion(folder: folder, both: MagCheckWords.engineRPM(s.lastReading.both, gearRatio))
                            }
                        } else {
                            // The buttons come first and the words that change below them, so a button is never
                            // somewhere else when the pilot reaches for it.
                            Card(title: "Mag switch position") { positions(p) }
                            Card(title: "Live") { live(p) }
                        }
                        startOver(p)
                        soundLink
                        Text("Advisory only. Your tachometer and your POH limits decide. This listens for RPM drop"
                             + (MagCheckAssist.comparesSound(engine) ? " and uneven firing, and it can miss a fouled plug" : " only")
                             + ": roughness that you feel still counts. A cylinder that fires on neither mag is not reported.")
                            .font(EngineType.small).foregroundStyle(p.textDim)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(16)
                    .id(Self.top)
                }
                .accessibilityIdentifier("magcheck-sheet")
                .onChange(of: listener.magSummary) { _, s in
                    guard let s else { return }
                    scroll.scrollTo(Self.top, anchor: .top)
                    // The result comes by itself, so VoiceOver has to be told. It is not told the steps before it:
                    // the microphone would hear them.
                    AccessibilityNotification.Announcement(MagCheckWords.verdict(s) + ". " + MagCheckWords.switchLine(s, isTwin: isTwin)).post()
                }
            }
            .background(p.bg)
            .safeAreaInset(edge: .bottom, spacing: 0) { EngineRecordingBar() }
            // iOS plays no alert sound while the microphone is open.
            .safeAreaInset(edge: .bottom, spacing: 0) { ConvectiveAlertStrip().dynamicTypeSize(...DynamicTypeSize.accessibility1) }
            .navigationTitle("Mag check")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {        // on one line it does not fit a small phone
                        Text("Mag check").font(.headline)
                        Text(aircraft.callsign.isEmpty ? aircraft.type : aircraft.callsign).font(.caption).foregroundStyle(p.textDim)
                    }
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(p.accent)
        .preferredColorScheme(model.theme.colorScheme)
        .onAppear {
            model.isEngineScreenOpen = true
            listener.beginMagCheck(aircraft)
        }
        .onDisappear {
            listener.endMagCheck()
            model.isEngineScreenOpen = false
        }
    }

    private var engine: PowerplantSpec { aircraft.powerplant ?? PowerplantSpec() }
    private var isTwin: Bool { engine.engineCount == 2 }
    private var gearRatio: Double { engine.gearRatio }
    private var guide: MagCheckGuide { MagCheckGuide(listener, engine) }

    /// Not at the top left: there is Cancel on every other page, and who reaches for that wants to keep what was read.
    private func startOver(_ p: Palette) -> some View {
        let isUntouched = listener.magSummary == nil && listener.magPosition == nil && listener.magRestart == nil
        return Button { Haptics.impact(.light); listener.resetMagCheck() } label: {
            Text("Start over").font(.callout.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 48)
                .background(p.surfaceAlt).foregroundStyle(isUntouched ? p.textDim : p.accent)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2).stroke(p.border, lineWidth: DS.Stroke.control))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plainHaptic)
        .disabled(isUntouched)
        .accessibilityIdentifier("magcheck-reset")
    }

    /// Two engines near the same RPM cannot be told apart by ear: the one that does not drop hides the drop of the other. In
    /// simulated healthy twins (2026-12-30) 984 of 1,000 checks were right with the other engine at idle (30 to 47% of redline), and
    /// 495 with both at run-up RPM.
    private func twinNote(_ p: Palette) -> some View {
        Text("Twin: check one engine at a time, with the other at idle. LEFT and RIGHT below are the mags of "
             + "the engine you are checking, not the engines.")
            .font(EngineType.strong).foregroundStyle(p.warn)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("magcheck-twin")
    }

    private var soundLink: some View {
        NavigationLink {
            EngineSoundDetailContent(aircraft: aircraft)
        } label: {
            Label("See the sound", systemImage: "waveform").font(EngineType.strong)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("magcheck-sound")
    }

    // MARK: positions

    private func positions(_ p: Palette) -> some View {
        let g = guide, isListening = listener.status == .listening, said = g.sentence(listener.status)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ForEach(MagCheckAssist.Position.allCases, id: \.rawValue) { pos in
                    positionButton(pos, g, p)
                }
            }
            Text(said.text)
                .font(EngineType.isLarge ? .title2.weight(.semibold) : .callout.weight(.semibold))
                .foregroundStyle(said.isWarning ? p.warn : p.text)     // never green: read is not good
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("magcheck-hint")
            if !isListening { MicrophoneSettingsButton(id: "magcheck-microphone") }
            if isListening, let note = g.tachNote {
                Text(note).font(EngineType.reading).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
            }
            if listener.latest?.clipped == true && g.canMoveDevice && MagCheckAssist.comparesSound(engine) {
                Text(MagCheckWords.tooLoud).font(EngineType.reading).foregroundStyle(p.warn).fixedSize(horizontal: false, vertical: true)
            }
            Text("If the engine quits or nearly quits on one mag, stop the check and go by your POH: that mag is bad, or the switch was on OFF.")
                .font(EngineType.reading).foregroundStyle(p.text)
                .fixedSize(horizontal: false, vertical: true)
            if g.position == nil {      // nobody reads this with the switch on one mag
                if MagCheckAssist.comparesSound(engine) {
                    Text(MagCheckWords.place).font(EngineType.reading).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("magcheck-place")
                }
                Text("BOTH, one mag, BOTH, the other mag, BOTH. Each time: turn the switch, tap the button with the same name once, and "
                     + "wait for the check mark (5 to 10 seconds). Leave throttle, mixture, prop and carb heat alone until the result "
                     + "shows. The radio comes first: talking only makes a reading take longer. Two mag switches? LEFT means left "
                     + "on, right off. Wrong button? Tap Start over.")
                    .font(EngineType.reading).foregroundStyle(p.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func positionButton(_ pos: MagCheckAssist.Position, _ g: MagCheckGuide, _ p: Palette) -> some View {
        let selected = g.position == pos, next = g.isNext(pos)
        let done = g.rpm[pos.rawValue] != nil
        let canTap = listener.canSelectMag(pos)
        return Button {
            Haptics.impact(.light)
            listener.selectMag(pos)
        } label: {
            VStack(spacing: 4) {
                Text(MagCheckGuide.name(pos)).font(EngineType.isLarge ? .title2.weight(.semibold) : .callout.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.5)
                Text(verbatim: g.label(pos)).font((EngineType.isLarge ? Font.title3 : .dsLabelS).monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            .frame(maxWidth: .infinity, minHeight: EngineType.isLarge ? 72 : 0).padding(.vertical, 14)
            .background(selected ? p.accentMuted : p.surfaceAlt)
            .foregroundStyle(selected || next ? p.accent : (canTap || done ? p.text : p.textDim))
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.r2)
                .stroke(selected || next ? p.accent : p.border, lineWidth: next ? 2 : DS.Stroke.control))
        }
        .buttonStyle(.plainHaptic)
        .disabled(!canTap)
        .opacity(canTap || done ? 1 : 0.5)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(next ? "Next" : "")
        .accessibilityIdentifier("magcheck-\(MagCheckGuide.name(pos).lowercased())")
    }

    // MARK: live

    /// No number before BOTH is tapped: with no switch position to go by, an engine at idle can read as 1.5
    /// or 2 times its RPM.
    private func live(_ p: Palette) -> some View {
        let g = guide
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: g.position == nil ? "—" : g.now.map(String.init) ?? "—")
                .font(.system(size: 40, weight: .semibold).monospacedDigit())
                .foregroundStyle(p.text)
            Text(gearRatio == 1 ? "RPM" : "RPM at the crankshaft").font(.dsLabelBold).foregroundStyle(p.textDim)
            Spacer()
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("magcheck-live")
    }

    // MARK: result

    /// What to do with the switch comes first, then the verdict and the reasons for it: on a phone, what is
    /// below the panels is off the screen.
    private func result(_ s: MagCheckAssist.Summary, _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(MagCheckWords.switchLine(s, isTwin: isTwin))
                .font(EngineType.isLarge ? .title3.weight(.semibold) : .callout.weight(.semibold))
                .foregroundStyle(s.isConfirmed || s.closing == .notHeard ? p.text : p.warn)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("magcheck-switch")
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: MagCheckWords.symbol(s))
                Text(MagCheckWords.verdict(s)).font(EngineType.isLarge ? .title3.weight(.semibold) : .callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(color(MagCheckWords.tone(s), p))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("magcheck-verdict")
            if s.findings.isEmpty, MagCheckAssist.comparesSound(s.engine), listener.magComb?.isCompared == true {
                Text(MagCheckWords.missed).font(EngineType.reading).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("magcheck-missed")
            }
            if Features.engineRecorder {
                Text("Test version: your tach and your POH decide.").font(EngineType.reading).foregroundStyle(p.text)
            }
            ForEach(MagCheckWords.explanations(s), id: \.self) { why in
                Text(why).font(EngineType.reading).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
            }
            if let note = MagCheckWords.closingNote(s, gearRatio) {
                Text(note).font(EngineType.reading).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("magcheck-closing")
            }
            ForEach([MagCheckWords.noDropNote(s), MagCheckWords.limitsNote(s)].compactMap { $0 }, id: \.self) { note in
                Text(note).font(EngineType.reading).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
            }
            row("Switch on LEFT", MagCheckWords.drop(s.left), prop: MagCheckWords.propDrop(s.left, gearRatio), out: MagCheckWords.isDropOut(.left, s), p)
            row("Switch on RIGHT", MagCheckWords.drop(s.right), prop: MagCheckWords.propDrop(s.right, gearRatio), out: MagCheckWords.isDropOut(.right, s), p)
            row("Difference", MagCheckWords.rpm(s.difference) + " RPM", prop: MagCheckWords.propDifference(s, gearRatio),
                out: MagCheckWords.isDifferenceOut(s), p)
            if !MagCheckAssist.comparesSound(s.engine) {
                Text(MagCheckWords.twinSound).font(EngineType.reading).foregroundStyle(p.textDim).fixedSize(horizontal: false, vertical: true)
            } else if let comb = listener.magComb, comb.isCompared {
                combs(comb, s, p)
            } else {
                Text(MagCheckWords.notCompared)
                    .font(EngineType.reading).foregroundStyle(p.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("magcheck-result")
    }

    private func color(_ t: MagCheckWords.Tone, _ p: Palette) -> Color {
        switch t {
        case .good: return p.good
        case .open: return p.text
        case .bad: return p.warn
        }
    }

    /// One averaged comb per switch position, with BOTH's level marked on each mag's between-firing tones. A
    /// mag that leaves a cylinder unfired lifts the low ones above those marks, and above the other mag's.
    private func combs(_ c: MagCheckAssist.Comb, _ s: MagCheckAssist.Summary, _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ForEach(MagCheckAssist.Position.allCases, id: \.rawValue) { pos in
                    VStack(spacing: 4) {
                        MagCombView(comb: c, position: pos, flagged: MagCheckWords.isRougher(pos, s), palette: p)
                            .frame(height: EngineType.isLarge ? 160 : 90)
                        Text(MagCheckWords.rise(c, pos)).font(EngineType.reading.monospacedDigit())
                            .foregroundStyle(MagCheckWords.isRougher(pos, s) ? p.warn : p.textDim)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(pos == .both ? "BOTH: the reference"
                                        : "\(MagCheckGuide.name(pos)): low between-firing tones \(MagCheckWords.rise(c, pos)) against \(MagCheckWords.against(c))")
                }
            }
            Text(MagCheckWords.combNote(c)).font(EngineType.small).foregroundStyle(p.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
    }

    private func row(_ k: String, _ v: String, prop: String?, out: Bool, _ p: Palette) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).font(EngineType.reading).foregroundStyle(p.textDim)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(v).font((EngineType.isLarge ? Font.title3 : .callout).monospacedDigit()).foregroundStyle(out ? p.warn : p.text)
                if let prop { Text(prop).font(EngineType.small.monospacedDigit()).foregroundStyle(p.textDim) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The type on the engine screens. An iPad is an arm's length away and shakes. iPhones have no room for larger type.
@MainActor
enum EngineType {
    static let isLarge = UIDevice.current.userInterfaceIdiom == .pad
    static let reading: Font = isLarge ? .callout : .dsLabel
    static let strong: Font = isLarge ? .callout.weight(.semibold) : .dsLabelBold
    static let small: Font = isLarge ? .footnote : .dsLabelS
}

/// iOS asks for the microphone only once. After a no, only the Settings app can allow it.
struct MicrophoneSettingsButton: View {
    let id: String
    /// Asked each time the page makes this view. In the body it would be asked only once: nothing else here changes.
    private let isRefused = AVAudioApplication.shared.recordPermission == .denied
    @Environment(\.openURL) private var openURL

    init(id: String) { self.id = id }

    var body: some View {
        if isRefused, let settings = URL(string: UIApplication.openSettingsURLString) {
            Button("Open the Settings app") { openURL(settings) }
                .font(.body.weight(.semibold)).frame(minHeight: 44).accessibilityIdentifier(id)
        }
    }
}

/// First on both engine screens. A rough engine in the air is when a pilot tries the mags, and there this is no help: a dead mag
/// stops the engine, and nothing here was tried in flight.
struct EngineGroundNote: View {
    @EnvironmentObject var model: AppModel
    /// What stands here on the ground, or nil. An iPad without GPS never knows that it is in the air.
    let onTheGround: String?

    var body: some View {
        let p = model.palette, isAirborne = model.isMovingFast
        if let text = isAirborne ? "You are moving fast. This is for the ground only. With a rough engine, go by your POH." : onTheGround {
            Text(text).font(isAirborne ? .headline : EngineType.isLarge ? .body : .callout)
                .foregroundStyle(isAirborne ? p.bad : p.text)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("engine-ground-only")
        }
    }
}

extension EngineListener.Status {
    /// One line a pilot can act on. `listening` is the caller's text for the normal case.
    func pilotText(listening: String) -> String {
        switch self {
        case .off: return "Not listening."
        case .listening: return listening
        case .waiting: return Features.engineInFlightListening ? "Waiting. The microphone is off between listening windows."
            : "The microphone is off."
        case .paused(.lowPowerMode): return "Paused: Low Power Mode is on."
        case .paused(.hot): return "Paused: the device is too hot. Put it in the shade."
        case .paused(.lowBattery): return "Paused: battery below 20%. Charge the device."
        case .unavailable(let why): return why
        }
    }
}

/// A small averaged order comb for one mag position.
struct MagCombView: View {
    let comb: MagCheckAssist.Comb
    let position: MagCheckAssist.Position
    let flagged: Bool
    let palette: Palette

    static let topDB = 10.0
    static let bottomDB = -45.0

    var body: some View {
        Canvas { ctx, size in
            let plot = CGRect(x: 0, y: 14, width: size.width, height: size.height - 14)
            ctx.fill(Path(plot), with: .color(palette.surfaceAlt))
            ctx.draw(Text(MagCheckGuide.name(position)).font(.system(size: 10, weight: .semibold))
                        .foregroundColor(flagged ? palette.warn : palette.textDim),
                     at: CGPoint(x: 0, y: 5), anchor: .leading)
            let n = EngineDisplayFrame.slots
            let slot = plot.width / CGFloat(n)
            let lines = comb.lineDB[position.rawValue]
            let reference = comb.referenceDB[position.rawValue]
            for k in 0..<n where lines[k].isFinite {
                let top = y(lines[k], plot), x = plot.minX + CGFloat(k) * slot
                let between = comb.kinds[k] == .between
                let counted = flagged && k < MagCheckAssist.roughSlots      // the tones the finding is about
                ctx.fill(Path(CGRect(x: x + slot * 0.2, y: top, width: max(1, slot * 0.6), height: plot.maxY - top)),
                         with: .color(between ? (counted ? palette.warn : palette.accent) : palette.textDim))
                guard between, position != .both, reference[k].isFinite else { continue }
                ctx.fill(Path(CGRect(x: x, y: y(reference[k], plot) - 0.75, width: slot, height: 1.5)), with: .color(palette.text))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.r2))
    }

    private func y(_ db: Double, _ plot: CGRect) -> CGFloat {
        let t = (Self.topDB - min(max(db, Self.bottomDB), Self.topDB)) / (Self.topDB - Self.bottomDB)
        return plot.minY + CGFloat(t) * plot.height
    }
}
