import AVFoundation
import UIKit

/// The screen lies in the grass, so the phone has to speak and to shake.
@MainActor
final class Announcer {
  var speaks = true
  private let voice = AVSpeechSynthesizer()
  private let feedback = UINotificationFeedbackGenerator()

  func say(_ text: String, _ type: UINotificationFeedbackGenerator.FeedbackType? = nil) {
    if let type { feedback.notificationOccurred(type) }
    guard speaks else { return }
    // Heard with the mute switch on as well.
    try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
    let u = AVSpeechUtterance(string: text)
    u.voice = AVSpeechSynthesisVoice(language: "zh-TW")
    u.volume = 0.7
    voice.speak(u)
  }
}
