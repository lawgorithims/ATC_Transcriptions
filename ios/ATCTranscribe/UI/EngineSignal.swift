import AudioToolbox
import UIKit

/// The one signal for a notice about the engine: two soft tones, a haptic (iPhone only), and the headline spoken when VoiceOver is on.
/// Like `StormSignal`, a system sound: it follows the silent switch and never touches the audio session. iOS plays neither it nor the
/// haptic while the microphone is open, so the listener closes that first.
@MainActor
enum EngineSignal {
    /// Registered once and kept for the life of the app. nil: the file is missing or will not load.
    private static let sound: SystemSoundID? = {
        guard let url = Bundle.main.url(forResource: "engine_notice", withExtension: "caf") else { return nil }
        var id: SystemSoundID = 0
        return AudioServicesCreateSystemSoundID(url as CFURL, &id) == kAudioServicesNoError ? id : nil
    }()

    static var hasSound: Bool { sound != nil }

    static func play(_ m: EngineMoment, _ engine: PowerplantSpec) {
        if let sound { AudioServicesPlaySystemSound(sound) }
        Haptics.warning()
        guard UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: NSAttributedString(string: EngineFlightWords.spoken(m, engine), attributes: [
            .accessibilitySpeechAnnouncementPriority: UIAccessibilityPriority.high]))
    }
}
