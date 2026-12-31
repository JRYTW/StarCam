import StarCore
import SwiftUI

struct PlanView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var places: PlaceFinder
  @Environment(\.dismiss) private var dismiss
  @State private var date = Date()

  var body: some View {
    NavigationStack {
      Group {
        if let plan = model.plan(for: date) { content(plan) } else { Message(icon: "location.slash", text: "需要位置才能計算。\n請到「設定 › StarCam」允許定位。") }
      }
      .navigationTitle("天空").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
    }
  }

  private func content(_ p: NightPlan) -> some View {
    List {
      Section {
        DatePicker("日期", selection: $date, displayedComponents: .date)
        NightCurve(plan: p).frame(height: 170).listRowInsets(EdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14))
      } footer: { Text("黃線：銀河中心的高度。灰線：月亮。深色區：天空全黑。") }
      Section {
        row("天空全黑", p.dark.map { "\($0.start.clock)–\($0.end.clock)" } ?? "無")
        row("銀河中心可拍", p.milkyWay.map { "\($0.start.clock)–\($0.end.clock)" } ?? "無")
        if let b = p.best { row("最高點", "\(b.time.clock)，\(Int(b.center))°，方位 \(Int(b.centerAzimuth))°") }
        row("月亮", "\(phase(p.moonAge))，亮度 \(Int(p.moonLight * 100))%")
      }
      Section("怎麼拍得好") {
        Text("離開城市。光害是最大的差別，比手機型號更重要。")
        Text("選月亮不在的夜晚。台灣銀河中心最好的季節是 4 到 9 月。")
        Text("把手機放在乾淨、不會晃的平面，鏡頭先擦乾淨，周圍不要有燈。")
      }
    }
  }

  private func row(_ a: String, _ b: String) -> some View { LabeledContent(a) { Text(b).monospacedDigit() } }

  private func phase(_ age: Double) -> String {
    switch age {
    case ..<0.03, 0.97...: return "新月"
    case ..<0.22: return "眉月"
    case ..<0.28: return "上弦月"
    case ..<0.47: return "盈凸月"
    case ..<0.53: return "滿月"
    case ..<0.72: return "虧凸月"
    case ..<0.78: return "下弦月"
    default: return "殘月"
    }
  }
}

private struct NightCurve: View {
  var plan: NightPlan
  var body: some View {
    Canvas { c, size in
      // From late afternoon to the morning.
      let s = plan.samples.filter { $0.sun < 8 }
      guard let first = s.first?.time, let last = s.last?.time, last > first else { return }
      let base = size.height - 18
      func x(_ t: Date) -> Double { t.timeIntervalSince(first) / last.timeIntervalSince(first) * size.width }
      func y(_ a: Double) -> Double { base - max(0, a) / 90 * (base - 4) }
      if let d = plan.dark { c.fill(Path(CGRect(x: x(d.start), y: 0, width: x(d.end) - x(d.start), height: base)), with: .color(Color(red: 0.1, green: 0.12, blue: 0.24))) }
      func curve(_ value: (NightPlan.Sample) -> Double) -> Path {
        var p = Path(), isUp = false
        for q in s {
          let v = value(q)
          if v > 0 { let k = CGPoint(x: x(q.time), y: y(v)); if isUp { p.addLine(to: k) } else { p.move(to: k) }; isUp = true } else { isUp = false }
        }
        return p
      }
      c.stroke(curve(\.moon), with: .color(Color(white: 0.6)), lineWidth: 1.5)
      c.stroke(curve(\.center), with: .color(Theme.accent), lineWidth: 2.5)
      c.fill(Path(CGRect(x: 0, y: base, width: size.width, height: 1)), with: .color(Theme.line))
      let calendar = Calendar.current
      for q in s where calendar.component(.minute, from: q.time) < 5 && calendar.component(.hour, from: q.time) % 3 == 0 {
        c.draw(Text("\(calendar.component(.hour, from: q.time)) 時").font(.caption2).foregroundStyle(Theme.quiet), at: CGPoint(x: min(max(x(q.time), 16), size.width - 16), y: size.height - 7))
      }
    }
    .accessibilityLabel("今晚銀河中心與月亮的高度")
  }
}
