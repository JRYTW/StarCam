import AVFoundation
import AVKit
import StarCore
import SwiftUI

/// Viewfinder and controls for everything on a tripod.
struct CameraView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var motion: MotionMonitor
  @EnvironmentObject private var places: PlaceFinder
  @ObservedObject var director: CaptureDirector
  @State private var control: Control?

  enum Control: String, CaseIterable, Identifiable {
    case length, shutter, iso, focus, kelvin, more
    var id: String { rawValue }
  }

  var body: some View {
    VStack(spacing: 10) {
      GeometryReader { g in
        let size = fit(g.size)
        ZStack {
          Viewfinder(session: director.camera.session)
          if model.settings.mode.isNight, let place = places.place, let m = motion.worldToDevice {
            SkyOverlay(projector: SkyProjector(worldToDevice: m, focal: size.height / 2 / tan((model.facts?.fieldOfView ?? 70) * .pi / 360)), place: place)
          }
          Level(roll: motion.roll)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .bottom) { if CameraController.available.count > 1 { lenses.padding(10) } }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      Text(model.settings.mode.hint).font(.footnote).foregroundStyle(Theme.quiet)
      if let control { ControlPanel(control: control, facts: model.facts).padding(.horizontal, 20) }
      strip
    }
    .onChange(of: model.settings.lens) { _, _ in Task { await model.look() } }
    .onChange(of: [model.settings.shutter ?? 0, Double(model.settings.iso ?? 0), Double(model.settings.focus ?? -1)]) { _, _ in Task { try? await model.applyManual() } }
  }

  private func fit(_ s: CGSize) -> CGSize { let w = min(s.width, s.height * 0.75); return CGSize(width: w, height: w / 0.75) }

  private var lenses: some View {
    HStack(spacing: 6) {
      ForEach(CameraController.available) { k in
        Button { model.settings.lens = k } label: {
          Text(k.name).font(.caption.weight(.semibold)).padding(.horizontal, 12).frame(height: 34)
            .foregroundStyle(k == model.settings.lens ? .black : .white).background(k == model.settings.lens ? Theme.accent : .black.opacity(0.55), in: Capsule())
        }
      }
    }
  }

  private var strip: some View {
    HStack(spacing: 0) {
      item(.length, "總時間", model.settings.length <= 0 ? "手動停" : spokenTime(model.settings.length))
      item(.shutter, "快門", model.settings.shutter.map(shutterName) ?? "自動")
      item(.iso, "ISO", model.settings.iso.map { "\(Int($0))" } ?? "自動")
      item(.focus, "對焦", model.settings.focus.map { String(format: "%.2f", $0) } ?? "自動")
      item(.kelvin, "白平衡", "\(Int(model.settings.kelvin))K")
      item(.more, "更多", "···")
    }.padding(.horizontal, 8)
  }

  private func item(_ c: Control, _ name: String, _ value: String) -> some View {
    Button { withAnimation(.snappy) { control = control == c ? nil : c } } label: {
      VStack(spacing: 2) {
        Text(name).font(.caption2).foregroundStyle(Theme.quiet)
        Text(value).font(.footnote.monospacedDigit().weight(.semibold)).foregroundStyle(control == c ? Theme.accent : .white).lineLimit(1).minimumScaleFactor(0.7)
      }.frame(maxWidth: .infinity, minHeight: 44)
    }
  }
}

private struct ControlPanel: View {
  @EnvironmentObject private var model: AppModel
  var control: CameraView.Control
  var facts: CameraController.Facts?

  var body: some View {
    Group {
      switch control {
      case .length: choices([(0, "手動停"), (10, "10 秒"), (30, "30 秒"), (60, "1 分"), (300, "5 分"), (600, "10 分"), (1200, "20 分"), (3600, "1 時"), (10800, "3 時")], $model.settings.length)
      case .shutter:
        VStack {
          Toggle("自動（越長越好）", isOn: Binding(get: { model.settings.shutter == nil }, set: { model.settings.shutter = $0 ? nil : min(1, facts?.maxExposure ?? 1) }))
          if let s = model.settings.shutter, let f = facts {
            Slider(value: Binding(get: { log2(s) }, set: { model.settings.shutter = pow(2, $0) }), in: log2(max(f.minExposure, 1.0 / 8000))...log2(f.maxExposure))
          }
          if let f = facts { Text("這顆鏡頭單張最長 \(shutterName(f.maxExposure))，更長的曝光由多張疊合而成").font(.footnote).foregroundStyle(Theme.quiet) }
        }
      case .iso:
        VStack {
          Toggle("自動", isOn: Binding(get: { model.settings.iso == nil }, set: { model.settings.iso = $0 ? nil : 3200 }))
          if let s = model.settings.iso, let r = facts?.isoRange {
            Slider(value: Binding(get: { log2(min(max(s, r.lowerBound), r.upperBound)) }, set: { model.settings.iso = pow(2, $0).rounded() }), in: log2(r.lowerBound)...log2(r.upperBound))
          }
        }
      case .focus:
        VStack {
          Toggle("用星點自動對焦", isOn: Binding(get: { model.settings.focus == nil }, set: { model.settings.focus = $0 ? nil : 0.9 }))
          if let f = model.settings.focus { Slider(value: Binding(get: { f }, set: { model.settings.focus = $0 }), in: 0...1) }
          if facts?.canFocus == false { Text("這顆鏡頭是固定焦距").font(.footnote).foregroundStyle(Theme.quiet) }
        }
      case .kelvin: Slider(value: $model.settings.kelvin, in: 2500...8000, step: 100)
      case .more: more
      }
    }
    .font(.subheadline)
    .padding(14)
    .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
  }

  private var more: some View {
    VStack(spacing: 10) {
      let mode = model.settings.mode
      if mode == .manual { Toggle("對齊星點", isOn: $model.settings.align) }
      if mode == .manual || mode == .milkyWay { Toggle("地景分開疊合", isOn: $model.settings.ground) }
      if mode.isNight { Toggle("剔除衛星與飛機", isOn: $model.settings.reject) }
      if mode == .starTrails {
        LabeledContent("彗星尾巴") { Picker("", selection: $model.settings.tail) { Text("無").tag(1.0); Text("長").tag(0.995); Text("短").tag(0.98) }.pickerStyle(.segmented) }
      }
      Toggle("製作縮時影片", isOn: $model.settings.makesTimeLapse)
      if mode.usesRAW { Toggle("保留每張 DNG", isOn: $model.settings.keepsRAW) }
      Stepper("倒數 \(Int(model.settings.delay)) 秒", value: $model.settings.delay, in: 0...30, step: 1)
      Stepper(model.settings.interval == 0 ? "連續拍攝" : "每 \(Int(model.settings.interval)) 秒一張", value: $model.settings.interval, in: 0...60, step: 1)
    }
  }

  private func choices(_ list: [(Double, String)], _ value: Binding<Double>) -> some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack {
        ForEach(list, id: \.0) { v, name in
          Button(name) { value.wrappedValue = v }.padding(.horizontal, 12).frame(height: 40)
            .foregroundStyle(value.wrappedValue == v ? .black : .white).background(value.wrappedValue == v ? Theme.accent : Theme.line, in: Capsule())
        }
      }
    }
  }
}

struct Viewfinder: UIViewRepresentable {
  let session: AVCaptureSession
  final class Preview: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var video: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
  }
  func makeUIView(context: Context) -> Preview {
    let v = Preview()
    v.video.session = session
    v.video.videoGravity = .resizeAspect
    return v
  }
  func updateUIView(_ v: Preview, context: Context) {}
}

private struct Level: View {
  var roll: Double
  var body: some View {
    let isLevel = abs(roll) < 0.7
    Rectangle().fill(isLevel ? Theme.accent : .white.opacity(0.5)).frame(width: 90, height: 1).rotationEffect(.degrees(-roll)).accessibilityHidden(true)
  }
}

/// The Milky Way, the pole and the points of the compass drawn over the viewfinder, before anything can be seen of them.
private struct SkyOverlay: View {
  var projector: SkyProjector
  var place: Astro.Place

  var body: some View {
    TimelineView(.periodic(from: .now, by: 30)) { t in
      Canvas { c, size in
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        func point(_ h: Astro.Horizontal) -> CGPoint? { projector.project(h).map { CGPoint(x: middle.x + $0.x, y: middle.y + $0.y) } }
        func line(_ list: [Astro.Horizontal?]) -> Path {
          var p = Path(), isOpen = false
          for h in list {
            if let h, let q = point(h) { if isOpen { p.addLine(to: q) } else { p.move(to: q) }; isOpen = true } else { isOpen = false }
          }
          return p
        }
        func label(_ s: String, _ h: Astro.Horizontal, _ color: Color) { if let q = point(h) { c.draw(Text(s).font(.caption2.weight(.semibold)).foregroundStyle(color), at: q) } }

        for (latitude, width) in [(-7.0, 1.0), (0, 2), (7, 1)] {
          let band = stride(from: 0.0, through: 360, by: 4).map { l -> Astro.Horizontal? in
            let h = Astro.horizontal(Astro.equatorial(galacticLongitude: l, latitude: latitude), at: place, t.date)
            return h.altitude > 0 ? h : nil
          }
          c.stroke(line(band), with: .color(Theme.accent.opacity(width == 2 ? 0.8 : 0.4)), style: StrokeStyle(lineWidth: width, dash: width == 2 ? [] : [3, 4]))
        }
        c.stroke(line(stride(from: 0.0, through: 360, by: 5).map { .init(azimuth: $0, altitude: 0) }), with: .color(.white.opacity(0.35)), lineWidth: 1)
        for (name, az) in [("北", 0.0), ("東", 90), ("南", 180), ("西", 270)] { label(name, .init(azimuth: az, altitude: 2), .white) }
        let center = Astro.horizontal(Astro.galacticCenter, at: place, t.date)
        if center.altitude > 0 { label("◉ 銀河中心", center, Theme.accent) }
        label("＋ 北極星", .init(azimuth: 0, altitude: place.latitude), .white.opacity(0.8))
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// The volume keys and the camera button release the shutter without a finger on the glass.
struct ShutterKeys: UIViewRepresentable {
  var action: () -> Void
  final class Holder { var action: () -> Void = {} }
  func makeCoordinator() -> Holder { Holder() }
  func makeUIView(context: Context) -> UIView {
    let v = UIView(), holder = context.coordinator
    holder.action = action
    if #available(iOS 17.2, *) {
      let i = AVCaptureEventInteraction { e in if e.phase == .ended { holder.action() } }
      i.isEnabled = true
      v.addInteraction(i)
    }
    return v
  }
  func updateUIView(_ v: UIView, context: Context) { context.coordinator.action = action }
}
