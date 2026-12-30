import AudioToolbox
import UIKit

/// The one signal for a new storm warning: a short sound, a haptic (iPhone only, no iPad has the
/// hardware), and the warning spoken when VoiceOver is on. `StormAnnouncer` decides when.
///
/// ⚠️ IT IS A SYSTEM SOUND SO THAT IT NEVER TOUCHES THE AUDIO SESSION. Transcription and the engine
/// listener own that session, and an `AVAudioPlayer` would share it. A system sound mixes with other
/// audio and follows the silent switch. iOS plays neither it nor the haptic while the microphone is
/// recording, which also keeps it out of the recording: then the banner and VoiceOver are the signal.
/// Do not set `allowHapticsAndSystemSoundsDuringRecording` to get round that.
@MainActor
enum StormSignal {

    /// Registered once and kept for the life of the app. nil = the file is missing or will not load.
    private static let sound: SystemSoundID? = {
        guard let url = Bundle.main.url(forResource: "storm_alert", withExtension: "caf") else { return nil }
        var id: SystemSoundID = 0
        return AudioServicesCreateSystemSoundID(url as CFURL, &id) == kAudioServicesNoError ? id : nil
    }()

    static var hasSound: Bool { sound != nil }

    static func play(_ warning: String) {
        if let sound { AudioServicesPlaySystemSound(sound) }
        Haptics.warning()
        guard UIAccessibility.isVoiceOverRunning else { return }
        // High priority: whatever VoiceOver is reading must not swallow it.
        let text = NSAttributedString(string: warning, attributes: [
            .accessibilitySpeechAnnouncementPriority: UIAccessibilityPriority.high])
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}
