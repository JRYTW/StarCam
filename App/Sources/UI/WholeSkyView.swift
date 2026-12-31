import StarCore
import SwiftUI

/// The main thing: put the phone down, and take it up again when the picture is ready.
struct WholeSkyView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var places: PlaceFinder
  @EnvironmentObject private var motion: MotionMonitor

  private let lengths: [(String, Double)] = [("快速", 180), ("標準", 600), ("精緻", 1800), ("極致", 3600)]

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 26) {
        VStack(alignment: .leading, spacing: 10) {
          Text("把手機螢幕朝下，平放在地上").font(.title2.weight(.semibold))
          Text(model.settings.startsWhenFlat ? "放穩後自動開始，拿起來就結束。" : "按下快門，放穩後開始，拿起來就結束。").foregroundStyle(Theme.quiet)
        }
        PhoneOnGround(isDown: motion.isFaceDown).frame(height: 150).frame(maxWidth: .infinity)
        TonightLine(plan: model.plan(), isDenied: places.isDenied)

        VStack(alignment: .leading, spacing: 10) {
          Text("拍攝時間").font(.subheadline).foregroundStyle(Theme.quiet)
          HStack(spacing: 8) {
            ForEach(lengths, id: \.1) { name, value in
              Button { model.settings.length = value } label: {
                VStack(spacing: 2) {
                  Text(name).font(.subheadline.weight(.semibold))
                  Text("\(Int(value / 60)) 分").font(.caption).opacity(0.8)
                }
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(model.settings.length == value ? .black : .white)
                .background(model.settings.length == value ? Theme.accent : Theme.panel, in: RoundedRectangle(cornerRadius: 12))
              }
            }
          }
          Text("時間越長，銀河越清楚、雜訊越少。").font(.footnote).foregroundStyle(Theme.quiet)
        }

        VStack(spacing: 0) {
          Toggle("平放後自動開始", isOn: $model.settings.startsWhenFlat).padding(.vertical, 10)
          Divider()
          Toggle(isOn: $model.settings.waitsForBestTime) {
            VStack(alignment: .leading, spacing: 2) {
              Text("等銀河升到最高再拍")
              if model.plan()?.milkyWay == nil, places.place != nil { Text("今晚沒有適合的時段，會立刻開始").font(.footnote).foregroundStyle(Theme.quiet) }
            }
          }.padding(.vertical, 10)
          if LensKind.ultraWide.device != nil {
            Divider()
            Toggle(isOn: $model.settings.twoLenses) {
              VStack(alignment: .leading, spacing: 2) {
                Text("自動雙鏡頭")
                Text("超廣角拍整片天空，主鏡頭加強中央").font(.footnote).foregroundStyle(Theme.quiet)
              }
            }.padding(.vertical, 10)
          }
        }
      }
      .padding(.horizontal, 22)
      .padding(.vertical, 10)
    }
  }
}

/// The phone seen from the side, with what its two lenses see.
private struct PhoneOnGround: View {
  var isDown: Bool
  var body: some View {
    Canvas { c, size in
      let ground = size.height - 14, middle = size.width / 2
      func cone(_ half: Double, _ color: Color) {
        var p = Path()
        let h = ground - 10
        p.move(to: CGPoint(x: middle, y: h))
        p.addLine(to: CGPoint(x: middle - tan(half * .pi / 180) * h, y: 0))
        p.addLine(to: CGPoint(x: middle + tan(half * .pi / 180) * h, y: 0))
        p.closeSubpath()
        c.fill(p, with: .linearGradient(SwiftUI.Gradient(colors: [color.opacity(0.34), color.opacity(0.03)]), startPoint: CGPoint(x: middle, y: h), endPoint: CGPoint(x: middle, y: 0)))
      }
      cone(53, Color(red: 0.5, green: 0.62, blue: 0.9))
      cone(36, Theme.accent)
      for k in 0..<46 {
        let x = Double((k * 7919) % 997) / 997 * size.width, y = Double((k * 6101) % 991) / 991 * size.height * 0.62, r = k % 7 == 0 ? 1.5 : 0.8
        c.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r * 2, height: r * 2)), with: .color(.white.opacity(0.75)))
      }
      c.fill(Path(roundedRect: CGRect(x: middle - 58, y: ground - 9, width: 116, height: 8), cornerRadius: 4), with: .color(isDown ? Theme.accent : Color(white: 0.75)))
      c.fill(Path(roundedRect: CGRect(x: middle - 14, y: ground - 13, width: 28, height: 5), cornerRadius: 2), with: .color(Color(white: 0.5)))
      c.fill(Path(CGRect(x: 0, y: ground, width: size.width, height: 1)), with: .color(Theme.line))
    }
    .accessibilityHidden(true)
  }
}

struct TonightLine: View {
  var plan: NightPlan?
  var isDenied: Bool

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: plan?.milkyWay == nil ? "moon.haze" : "sparkles").foregroundStyle(Theme.accent).frame(width: 24)
      Text(text).font(.subheadline)
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
  }

  private var text: String {
    guard let plan else { return isDenied ? "開啟定位後，會告訴你今晚銀河幾點最高。" : "正在取得位置…" }
    if let m = plan.milkyWay, let b = plan.best { return "銀河中心 \(m.start.clock)–\(m.end.clock) 可拍，\(b.time.clock) 最高（\(Int(b.center))°）" }
    guard let dark = plan.dark else { return "今晚天空不會全黑。" }
    // The moon matters only while it is up.
    let night = plan.samples.filter { dark.contains($0.time) }, moonless = night.filter { $0.moon < 0 }
    if plan.moonLight > 0.4, moonless.count < night.count {
      let light = "今晚月亮很亮（\(Int(plan.moonLight * 100))%）"
      guard let a = moonless.first?.time, let b = moonless.last?.time, b.timeIntervalSince(a) > 1800 else { return light + "，整晚都在天空，銀河會被蓋過。" }
      return light + "，\(a.clock)–\(b.clock) 月亮不在天空，適合拍攝。"
    }
    return "這個季節銀河中心晚上不在天空，仍拍得到較暗的銀河帶。天空全黑 \(dark.start.clock)–\(dark.end.clock)。"
  }
}
