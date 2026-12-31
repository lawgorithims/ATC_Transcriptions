import SwiftUI

/// The verdict and the conditions behind it. Every line is something the detector actually checks, so
/// the pilot can see which one decided the outcome, including why it is NOT judging right now. While the
/// microphone is off, only the reason for that is shown. Without in-flight listening there is no learned
/// normal to judge against, so the verdict says that and the lines about it are left out.
struct EngineEvidenceView: View {
    @ObservedObject var listener: EngineListener
    let frame: EngineDisplayFrame
    let gearRatio: Double
    let palette: Palette

    enum Mark { case ok, flag, info }

    struct Line: Identifiable {
        let id: Int
        let mark: Mark
        let text: String
    }

    var body: some View {
        let v = verdict
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: v.icon)
                Text(v.text).font(EngineType.strong)
            }
            .foregroundStyle(v.color)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("engine-sound-verdict")
            if listener.status == .listening { evidence } else { MicrophoneSettingsButton(id: "engine-sound-microphone") }
        }
    }

    @ViewBuilder private var evidence: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(lines) { l in row(l) }
        }
        if frame.hasLock {      // in simulated cabins (2026-12-30) 1 in 8 airplanes did at idle
            Text("Compare the RPM with your tach. At idle it can read 1.5, 2 or 3 times too high.")
                .font(EngineType.small).foregroundStyle(palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        if Features.engineInFlightListening { persistence }
        if frame.horDeltaDB.isFinite {
            gauge("Between-firing tones", z: frame.zHOR, deltaDB: frame.horDeltaDB)
            gauge("Noise floor", z: frame.zFloor, deltaDB: frame.floorDeltaDB)
        }
    }

    // MARK: verdict

    private var verdict: (text: String, icon: String, color: Color) {
        if listener.status != .listening {
            return (listener.status.pilotText(listening: "Listening."), "mic.slash", palette.warn)
        }
        switch listener.assessment {
        case .differsFromBaseline:
            return ("Differs from this engine's normal", "exclamationmark.triangle", palette.warn)
        case .normal:
            return ("Sounds like this engine's normal", "checkmark.circle", palette.good)
        case .noAssessment(.noBaseline) where !Features.engineInFlightListening:
            return ("Engine heard. This screen shows its sound and does not judge it.", "waveform", palette.text)
        case .noAssessment(let why):
            return ((Features.engineInFlightListening ? "Not judging: " : "Waiting: ") + Self.reason(why),
                    "pause.circle", palette.textDim)
        case nil:
            return ("Listening for the engine…", "waveform", palette.textDim)
        }
    }

    static func reason(_ r: EngineSoundAssessment.Reason) -> String {
        switch r {
        case .notMeasured: return "engine tones not found"
        case .lowConfidence: return "engine tones too faint"
        case .rpmChanging: return "RPM is changing"
        case .clipped: return "input too loud"
        case .noBaseline: return "normal not learned yet at this RPM"
        case .grace: return "expected roughness period"
        }
    }

    // MARK: checklist

    private var lines: [Line] {
        var out: [Line] = []
        guard let r = listener.latest else { return out }
        if frame.hasLock {
            out.append(Line(id: 0, mark: .ok, text: String(format: "Engine found at %@, tones %.0f dB above the gaps",
                                                           MagCheckWords.engineRPM(frame.rpm, gearRatio), frame.confidence * 10)))
        } else {
            out.append(Line(id: 0, mark: .flag, text: "Engine tones not found yet"))
        }
        if frame.hasLock && !r.clipped {
            let changing = listener.assessment == .noAssessment(.rpmChanging)
            out.append(Line(id: 1, mark: changing ? .flag : .ok, text: changing ? "RPM changing: waits for it to settle" : "RPM steady"))
        }
        // Not during a mag check: another place for the device would spoil it (`MagCheckGuide.canMoveDevice`).
        let tooLoud = "Input too loud" + (listener.isCheckingMags && listener.magSummary == nil ? "" : ": move the device off the glareshield")
        out.append(Line(id: 2, mark: r.clipped ? .flag : .ok, text: r.clipped ? tooLoud : "Input level fine"))
        if Features.engineInFlightListening { out.append(baselineLine) }
        if frame.horDeltaDB.isFinite {
            out.append(Line(id: 4, mark: frame.zHOR > RoughnessMonitor.zAlert ? .flag : .ok,
                            text: String(format: "Between-firing tones %+.1f dB from normal", frame.horDeltaDB)))
            out.append(Line(id: 5, mark: frame.zFloor > RoughnessMonitor.zAlert ? .flag : .ok,
                            text: String(format: "Noise floor %+.1f dB from normal", frame.floorDeltaDB)))
        }
        return out
    }

    private var baselineLine: Line {
        let n = frame.baselineWindows, need = PowerplantBaseline.minWindows
        if n >= need {
            return Line(id: 3, mark: .ok, text: "Normal learned from \(n) windows near \(MagCheckWords.rpm(frame.rpm)) RPM")
        }
        return Line(id: 3, mark: .info, text: "Normal at this RPM: \(n) of \(need) windows learned. "
                    + "It is learned in flight, so ground checks are not judged against it.")
    }

    private func row(_ l: Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: l.mark == .ok ? "checkmark" : (l.mark == .flag ? "exclamationmark.triangle" : "info.circle"))
                .font(EngineType.reading)
                .foregroundStyle(l.mark == .ok ? palette.good : (l.mark == .flag ? palette.warn : palette.textDim))
                .frame(width: EngineType.isLarge ? 20 : 14)
            Text(l.text).font(EngineType.reading).foregroundStyle(palette.text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: persistence and gauges

    private var persistence: some View {
        let n = listener.persistenceCount
        var flagged = 0
        for i in 0..<n where listener.persistenceFlag(i) == true { flagged += 1 }
        return HStack(spacing: 6) {
            ForEach(0..<RoughnessMonitor.of, id: \.self) { i in
                Circle()
                    .fill(i < n ? (listener.persistenceFlag(i) == true ? palette.warn : palette.good.opacity(0.35)) : palette.surfaceAlt)
                    .overlay(Circle().stroke(palette.border, lineWidth: 0.5))
                    .frame(width: 14, height: 14)
            }
            Text("\(flagged) of the last \(n) windows above normal; the alert needs \(RoughnessMonitor.need)")
                .font(.dsLabelS).foregroundStyle(palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    /// A bar from normal (left) to well outside it (right), with the alert threshold marked.
    private func gauge(_ label: String, z: Double, deltaDB: Double) -> some View {
        let scale = 2 * RoughnessMonitor.zAlert
        let pos = z.isFinite ? min(max(z, 0), scale) / scale : 0
        let over = z > RoughnessMonitor.zAlert
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label).font(.dsLabelS).foregroundStyle(palette.textDim)
                Spacer()
                Text(String(format: "%.1f σ", z.isFinite ? z : 0)).font(.dsLabelS.monospacedDigit())
                    .foregroundStyle(over ? palette.warn : palette.text)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(palette.surfaceAlt)
                    RoundedRectangle(cornerRadius: 2).fill(palette.good.opacity(0.25)).frame(width: g.size.width * 0.5)
                    Rectangle().fill(palette.textDim).frame(width: 1, height: 14).offset(x: g.size.width * 0.5)
                    RoundedRectangle(cornerRadius: 2).fill(over ? palette.warn : palette.good)
                        .frame(width: 4, height: 14).offset(x: max(0, g.size.width * pos - 2))
                }
            }
            .frame(height: 10)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: "%@: %.1f standard deviations from normal, alert at %.0f.", label, z, RoughnessMonitor.zAlert))
    }
}
