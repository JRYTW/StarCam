import StarCore
import SwiftUI

@MainActor
final class EditorModel: ObservableObject {
  @Published var shot: Shot { didSet { if shot.look != oldValue.look { render() } } }
  @Published private(set) var image: CGImage?
  /// Whether the picture on the screen is the chart already.
  @Published private(set) var isChart = false
  @Published private(set) var isBusy = true
  @Published private(set) var isWorking = false
  @Published var problem: String?
  @Published private(set) var showsChart = false
  @Published private(set) var size = ""

  private let gpu = GPU.shared
  private let queue = DispatchQueue(label: "starcam.editor", qos: .userInitiated)
  private var layers: Layers?
  private var chart: Layers?
  private var isRendering = false, isStale = false

  init(_ s: Shot) { shot = s }

  private func background<T>(_ body: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result { try autoreleasepool { try body() } }) } }
  }

  func load() async {
    guard layers == nil, let gpu else { return }
    let s = shot
    do {
      layers = try await background { try ShotStore.shared.load(s, gpu) }
      size = ByteCountFormatter.string(fromByteCount: ShotStore.shared.size(s.id), countStyle: .file)
      render()
    } catch {
      problem = error.localizedDescription
      isBusy = false
    }
  }

  var canChart: Bool { shot.mode == .wholeSky && shot.lens != nil && shot.hasSky }

  func toggleChart() async {
    if showsChart { showsChart = false; render(); return }
    guard let gpu, let layers else { return }
    if chart == nil {
      isWorking = true
      defer { isWorking = false }
      let s = shot
      do { chart = try await background { try StarChart.make(gpu, s, layers) } } catch { problem = error.localizedDescription }
    }
    showsChart = chart != nil
    render()
  }

  private var current: (Layers, Shot)? {
    if showsChart, let chart {
      var s = shot
      // The chart has a shape of its own; the old surface of light pollution does not fit on it.
      s.margin = 0
      s.gradient = chartGradient ?? StarCore.Gradient.none
      return (chart, s)
    }
    return layers.map { ($0, shot) }
  }
  private var chartGradient: StarCore.Gradient?

  /// Only the newest wish counts while the slider moves.
  func render() {
    guard let gpu else { return }
    if isRendering { isStale = true; return }
    guard let (l, s) = current else { return }
    isRendering = true
    let needsGradient = showsChart && chartGradient == nil, isForChart = showsChart
    Task {
      do {
        let r = try await background { () -> (CGImage, StarCore.Gradient) in
          let g = needsGradient ? StarCore.Gradient.fit(l.small(max(4, l.width / 336)), look: s.look) : s.gradient
          let step = l.width > 3000 ? 4 : 2
          return (Exporter.crop(try Renderer(gpu).image(l, s.look, g, step: step), s.margin / step), g)
        }
        image = r.0
        isChart = isForChart
        if needsGradient { chartGradient = r.1 }
      } catch { problem = error.localizedDescription }
      isRendering = false
      isBusy = false
      if isStale { isStale = false; render() }
    }
  }

  func automatic() {
    guard let l = layers else { return }
    let start = shot.mode.isNight ? CaptureDirector.nightLook(shot.mode) : Look.day
    Task {
      guard let r = try? await background({ Renderer.automatic(l, start: start) }) else { return }
      shot.gradient = r.1
      chartGradient = nil
      shot.look = r.0
      render()
    }
  }

  func save() async {
    try? ShotStore.shared.save(shot)
    guard let gpu, let layers else { return }
    let s = shot
    try? await background {
      let i = Exporter.crop(try Renderer(gpu).image(layers, s.look, s.gradient, step: 4), s.margin / 4)
      try Exporter.write(i, to: ShotStore.shared.thumbnail(s.id), type: .jpeg, up: s.up, shot: nil, quality: 0.85)
    }
  }

  func export(_ f: ExportFormat) async -> URL? {
    guard let gpu, let (l, s) = current else { return nil }
    isWorking = true
    defer { isWorking = false }
    do { return try await background { try Exporter(gpu: gpu).export(s, l, as: f) } } catch { problem = error.localizedDescription; return nil }
  }
}

struct EditorView: View {
  @StateObject private var editor: EditorModel
  @EnvironmentObject private var model: AppModel
  @Environment(\.dismiss) private var dismiss
  @State private var note: String?
  @State private var tab = Tab.light
  @State private var shared: SharedFile?
  @State private var saved = false
  @State private var zoom = 1.0
  @State private var zoomStart = 1.0
  @State private var shift = CGSize.zero
  @State private var shiftStart = CGSize.zero

  enum Tab: String, CaseIterable, Identifiable {
    case light = "光線", sky = "天空", detail = "細節", color = "色彩", info = "資訊"
    var id: String { rawValue }
  }
  struct SharedFile: Identifiable { let id = UUID(); var url: URL }

  init(shot: Shot, note: String?) {
    _editor = StateObject(wrappedValue: EditorModel(shot))
    _note = State(initialValue: note)
  }

  var body: some View {
    VStack(spacing: 0) {
      bar
      picture
      if let note { Text(note).font(.footnote).foregroundStyle(Theme.quiet).padding(8) }
      Picker("", selection: $tab) { ForEach(Tab.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).padding(.horizontal, 16).padding(.vertical, 10)
      ScrollView { sliders.padding(.horizontal, 20).padding(.bottom, 16) }.frame(height: 220)
    }
    .background(Color.black.ignoresSafeArea())
    .task { await editor.load() }
    .sheet(item: $shared) { ShareSheet(url: $0.url) }
    .alert("無法完成", isPresented: Binding(get: { editor.problem != nil }, set: { if !$0 { editor.problem = nil } })) { Button("好", role: .cancel) {} } message: { Text(editor.problem ?? "") }
  }

  private var bar: some View {
    HStack(spacing: 18) {
      Button("完成") { Task { await editor.save(); model.reload(); dismiss() } }
      Spacer()
      if editor.canChart {
        Button { Task { await editor.toggleChart() } } label: { Image(systemName: editor.showsChart ? "circle.circle.fill" : "circle.circle") }.accessibilityLabel("魚眼星圖")
      }
      Button { editor.automatic() } label: { Image(systemName: "wand.and.stars") }.accessibilityLabel("自動調整")
      Button { Task { await saveToPhotos() } } label: { Image(systemName: saved ? "checkmark" : "square.and.arrow.down") }.accessibilityLabel("存到照片")
      Menu {
        ForEach(ExportFormat.allCases) { f in Button { Task { if let u = await editor.export(f) { shared = SharedFile(url: u) } } } label: { Text(f.name); Text(f.note) } }
        ForEach(ShotStore.shared.files(editor.shot.id, ending: "mov"), id: \.self) { u in Button("縮時影片") { shared = SharedFile(url: u) } }
      } label: { Image(systemName: "square.and.arrow.up") }.accessibilityLabel("匯出")
    }
    .font(.title3).disabled(editor.isBusy || editor.isWorking).padding(.horizontal, 20).frame(height: 48)
  }

  private var picture: some View {
    GeometryReader { g in
      ZStack {
        if let i = editor.image {
          Image(i, scale: 1, orientation: editor.isChart ? .up : CaptureView.orientation(editor.shot.up), label: Text(editor.isChart ? "魚眼星圖" : "作品")).resizable().accessibilityIdentifier(editor.isChart ? "chart" : "picture").scaledToFit().scaleEffect(zoom).offset(shift)
        }
        if editor.isBusy || editor.isWorking { ProgressView().controlSize(.large) }
      }
      .frame(width: g.size.width, height: g.size.height).clipped().contentShape(Rectangle())
      .gesture(MagnifyGesture().onChanged { zoom = min(max(zoomStart * $0.magnification, 1), 8) }.onEnded { _ in zoomStart = zoom; if zoom == 1 { recenter() } }
        .simultaneously(with: DragGesture().onChanged { if zoom > 1 { shift = CGSize(width: shiftStart.width + $0.translation.width, height: shiftStart.height + $0.translation.height) } }.onEnded { _ in shiftStart = shift }))
      .onTapGesture(count: 2) { withAnimation { zoom = zoom > 1 ? 1 : 3; zoomStart = zoom; recenter() } }
    }
  }

  private func recenter() { shift = .zero; shiftStart = .zero }

  private func saveToPhotos() async {
    guard let u = await editor.export(.heic) else { return }
    do {
      try await Exporter.saveToPhotos(u)
      saved = true
      try? await Task.sleep(nanoseconds: 1_500_000_000)
      saved = false
    } catch { editor.problem = error.localizedDescription }
  }

  @ViewBuilder private var sliders: some View {
    let night = editor.shot.look.curve == .night
    VStack(spacing: 12) {
      switch tab {
      case .light:
        slider("曝光", \.exposure, -3...3)
        if night {
          // The midtone works in steps of light, not in numbers.
          LabeledSlider(name: "提亮", value: Binding(get: { -log2(editor.shot.look.midtone) }, set: { editor.shot.look.midtone = pow(2, -$0) }), range: 0.5...10)
          LabeledSlider(name: "黑位", value: Binding(get: { editor.shot.look.black * 1000 }, set: { editor.shot.look.black = min($0 / 1000, editor.shot.look.white - 0.0005) }), range: blackRange)
        }
        slider("對比", \.contrast, -0.5...1)
        if editor.shot.hasGround, editor.shot.hasSky { slider("地景亮度", \.ground, 0...5) }
        if editor.shot.hasTrails { slider("軌跡強度", \.trails, 0...1.5) }
      case .sky:
        slider("去光害", \.gradient, 0...1)
        slider("銀河結構", \.structure, 0...1.5)
        slider("縮小星點", \.starReduction, 0...1)
        slider("暗角修正", \.vignette, 0...2)
      case .detail:
        slider("降噪", \.denoise, 0...1)
        slider("色彩降噪", \.colorDenoise, 0...1)
        slider("清晰度", \.clarity, 0...1)
        slider("銳利度", \.sharpen, 0...1)
      case .color:
        slider("色溫", \.temperature, -1...1)
        slider("色調", \.tint, -1...1)
        slider("飽和度", \.saturation, 0...2.5)
      case .info: info
      }
    }
  }

  /// Around where the automatic has put it, whatever the light was.
  private var blackRange: ClosedRange<Float> {
    let w = max(editor.shot.look.white * 1000, 2)
    return min(-w * 0.1, editor.shot.look.black * 1000)...max(w * 0.3, editor.shot.look.black * 1000)
  }

  private func slider(_ name: String, _ path: WritableKeyPath<Look, Float>, _ range: ClosedRange<Float>) -> some View {
    LabeledSlider(name: name, value: Binding(get: { editor.shot.look[keyPath: path] }, set: { editor.shot.look[keyPath: path] = $0 }), range: range)
  }

  private var info: some View {
    let s = editor.shot
    return VStack(spacing: 10) {
      line("模式", s.mode.name)
      line("鏡頭", s.lenses.map(\.name).joined(separator: "＋"))
      line("疊合", "\(s.frames) 張，共 \(spokenTime(s.seconds))")
      line("單張", "\(shutterName(s.shutter))，ISO \(Int(s.iso))")
      line("雜訊改善", String(format: "%.1f 級", ExposureMath.gain(frames: s.frames)))
      line("尺寸", "\(s.width - 2 * s.margin) × \(s.height - 2 * s.margin)")
      if !s.meteors.isEmpty { line("流星候選", "\(s.meteors.count) 顆，DNG 在「檔案」App 裡") }
      line("佔用空間", editor.size)
    }.font(.subheadline)
  }
  private func line(_ a: String, _ b: String) -> some View { LabeledContent(a) { Text(b).foregroundStyle(.white) }.foregroundStyle(Theme.quiet) }
}

struct LabeledSlider: View {
  var name: String
  @Binding var value: Float
  var range: ClosedRange<Float>
  var body: some View {
    HStack(spacing: 12) {
      Text(name).font(.subheadline).frame(width: 76, alignment: .leading)
      Slider(value: $value, in: range).accessibilityLabel(name)
      Text(String(format: "%.2f", value)).font(.caption.monospacedDigit()).foregroundStyle(Theme.quiet).frame(width: 44, alignment: .trailing)
    }.frame(minHeight: 36)
  }
}

struct ShareSheet: UIViewControllerRepresentable {
  var url: URL
  func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
  func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}
