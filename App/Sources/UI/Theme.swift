import SwiftUI

enum Theme {
  static let accent = Color(red: 0.98, green: 0.76, blue: 0.42)
  static let panel = Color(white: 0.09)
  static let line = Color(white: 0.2)
  static let quiet = Color(white: 0.62)
}

/// Red light leaves the eyes used to the dark. Sheets do not take it over from the page below, so each of them has it.
struct RedLight: ViewModifier {
  var isOn: Bool
  func body(content: Content) -> some View { content.colorMultiply(isOn ? Color(red: 1, green: 0.16, blue: 0.1) : .white) }
}

struct Message: View {
  var icon: String
  var text: String
  var body: some View {
    VStack(spacing: 14) {
      Image(systemName: icon).font(.system(size: 34, weight: .light)).foregroundStyle(Theme.quiet)
      Text(text).multilineTextAlignment(.center).foregroundStyle(Theme.quiet)
    }
    .padding(32)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

struct ShutterButton: View {
  var isBusy: Bool
  var action: () -> Void
  var body: some View {
    Button(action: action) {
      ZStack {
        Circle().strokeBorder(.white.opacity(0.9), lineWidth: 3).frame(width: 76, height: 76)
        RoundedRectangle(cornerRadius: isBusy ? 7 : 31).fill(Theme.accent).frame(width: isBusy ? 30 : 62, height: isBusy ? 30 : 62)
      }
      .animation(.snappy, value: isBusy)
    }
    .accessibilityLabel(isBusy ? "結束並出圖" : "開始拍攝")
  }
}

extension Date {
  var clock: String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_TW")
    f.dateFormat = "HH:mm"
    return f.string(from: self)
  }
}

func spokenTime(_ s: Double) -> String {
  let n = Int(s.rounded())
  return n >= 3600 ? String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) : String(format: "%d:%02d", n / 60, n % 60)
}

func shutterName(_ s: Double) -> String { s >= 0.3 ? String(format: s == s.rounded() ? "%.0f 秒" : "%.1f 秒", s) : "1/\(Int((1 / s).rounded()))" }
