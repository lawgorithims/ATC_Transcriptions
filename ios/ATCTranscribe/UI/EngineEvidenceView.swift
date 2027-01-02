import SwiftUI

/// Is the engine heard, and what stands in the way when it is not. While the microphone is off, only the reason for that is shown. The sound
/// is not judged here: comparing an engine with itself is for listening in flight (`EngineFlightCard`).
struct EngineEvidenceView: View {
    @ObservedObject var listener: EngineListener
    let frame: EngineDisplayFrame
    let gearRatio: Double
    let palette: Palette

    struct Line: Identifiable {
        let id: Int
        let isGood: Bool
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
    }

    private var verdict: (text: String, icon: String, color: Color) {
        if listener.status != .listening {
            return (listener.status.pilotText(listening: "Listening."), "mic.slash", palette.warn)
        }
        switch listener.windowState {
        case .heard: return ("Engine heard", "waveform", palette.text)
        case .notFound: return ("Waiting: engine tones not found", "pause.circle", palette.textDim)
        case .faint: return ("Waiting: engine tones too faint", "pause.circle", palette.textDim)
        case .changing: return ("Waiting: RPM is changing", "pause.circle", palette.textDim)
        case .tooLoud: return ("Waiting: input too loud", "pause.circle", palette.textDim)
        case nil: return ("Listening for the engine…", "waveform", palette.textDim)
        }
    }

    private var lines: [Line] {
        var out: [Line] = []
        guard let r = listener.latest else { return out }
        if frame.hasLock {
            out.append(Line(id: 0, isGood: true, text: String(format: "Engine found at %@, tones %.0f dB above the gaps",
                                                              MagCheckWords.engineRPM(frame.rpm, gearRatio), frame.confidence * 10)))
        } else {
            out.append(Line(id: 0, isGood: false, text: "Engine tones not found yet"))
        }
        if frame.hasLock && !r.clipped {
            let changing = listener.windowState == .changing
            out.append(Line(id: 1, isGood: !changing, text: changing ? "RPM changing: waits for it to settle" : "RPM steady"))
        }
        // Not during a mag check: another place for the device would spoil it (`MagCheckGuide.canMoveDevice`).
        let tooLoud = "Input too loud" + (listener.isCheckingMags && listener.magSummary == nil ? "" : ": move the device off the glareshield")
        out.append(Line(id: 2, isGood: !r.clipped, text: r.clipped ? tooLoud : "Input level fine"))
        return out
    }

    private func row(_ l: Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: l.isGood ? "checkmark" : "exclamationmark.triangle")
                .font(EngineType.reading)
                .foregroundStyle(l.isGood ? palette.good : palette.warn)
                .frame(width: EngineType.isLarge ? 20 : 14)
            Text(l.text).font(EngineType.reading).foregroundStyle(palette.text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
