import StarCore
import SwiftUI

struct CaptureView: View {
  @ObservedObject var director: CaptureDirector

  var body: some View {
    VStack(spacing: 18) {
      ZStack {
        if let i = director.preview {
          Image(decorative: i, scale: 1, orientation: Self.orientation(director.previewUp)).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
          status
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      if director.preview != nil { Text(title).font(.headline) }
      if director.phase == .capturing || director.progress > 0 {
        ProgressView(value: director.progress).padding(.horizontal, 24)
        HStack(spacing: 0) {
          figure("\(director.accepted)", "已疊合")
          figure("\(director.rejected)", "已剔除")
          figure("\(director.stars)", "星星")
          if director.meteorCount > 0 { figure("\(director.meteorCount)", "流星") }
          figure(spokenTime(director.remaining), director.progress > 0 ? "剩餘" : "已過")
        }
      }
      if let p = director.lastProblem { Text(p).font(.footnote).foregroundStyle(Theme.quiet).multilineTextAlignment(.center).padding(.horizontal, 24) }
    }
    .padding(.bottom, 8)
  }

  static func orientation(_ up: UpDirection) -> Image.Orientation {
    switch up {
    case .top: return .up
    case .right: return .left
    case .bottom: return .down
    case .left: return .right
    }
  }

  private func figure(_ value: String, _ name: String) -> some View {
    VStack(spacing: 2) {
      Text(value).font(.title3.monospacedDigit().weight(.medium))
      Text(name).font(.caption).foregroundStyle(Theme.quiet)
    }.frame(maxWidth: .infinity)
  }

  @ViewBuilder private var status: some View {
    VStack(spacing: 16) {
      if case .countdown(let n) = director.phase {
        Text("\(n)").font(.system(size: 110, weight: .thin).monospacedDigit())
      } else if case .waitingForFlat = director.phase {
        Image(systemName: "iphone.gen3").font(.system(size: 54, weight: .ultraLight)).rotationEffect(.degrees(90)).foregroundStyle(Theme.accent)
        Text(title).font(.title3)
      } else {
        ProgressView().controlSize(.large)
        Text(title).font(.title3).multilineTextAlignment(.center)
      }
    }.padding(24)
  }

  private var title: String {
    switch director.phase {
    case .waitingForTime(let t): return "會在 \(t.clock) 自動開始，可以先平放好"
    case .waitingForFlat: return "請把螢幕朝下平放"
    case .countdown(let n): return "\(n)"
    case .preparing(let what), .developing(let what): return what
    case .capturing: return "\(director.lensName)拍攝中"
    default: return ""
    }
  }
}
