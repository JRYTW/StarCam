import AVFoundation
import StarCore
import SwiftUI

/// Leads through a capture from "put the phone down" to the finished picture.
@MainActor
final class CaptureDirector: ObservableObject {
  enum Phase: Equatable {
    case idle
    case waitingForTime(Date)
    case waitingForFlat
    case countdown(Int)
    case preparing(String)
    case capturing
    case developing(String)
    case done(UUID)
    case failed(String)

    var isBusy: Bool {
      switch self {
      case .idle, .done, .failed: return false
      default: return true
      }
    }
  }

  @Published private(set) var phase = Phase.idle
  @Published private(set) var progress = 0.0
  @Published private(set) var accepted = 0
  @Published private(set) var rejected = 0
  @Published private(set) var stars = 0
  @Published private(set) var remaining = 0.0
  @Published private(set) var lensName = ""
  @Published private(set) var lastProblem: String?
  @Published private(set) var preview: CGImage?
  @Published private(set) var previewUp = UpDirection.top
  @Published private(set) var meteorCount = 0

  let camera: CameraController
  private let gpu: GPU
  private let motion: MotionMonitor
  private let places: PlaceFinder
  private let announcer = Announcer()
  private let work = DispatchQueue(label: "starcam.stack", qos: .userInitiated)
  private var task: Task<Void, Never>?
  private var stops = false

  init(gpu: GPU, camera: CameraController, motion: MotionMonitor, places: PlaceFinder) {
    self.gpu = gpu
    self.camera = camera
    self.motion = motion
    self.places = places
  }

  // MARK: Orders

  func start(_ s: CaptureSettings) {
    guard !phase.isBusy else { return }
    stops = false
    preview = nil
    lastProblem = nil
    (accepted, rejected, stars, progress, meteorCount) = (0, 0, 0, 0, 0)
    announcer.speaks = s.speaks
    phase = .preparing("準備中")
    UIApplication.shared.isIdleTimerDisabled = true
    task = Task { [weak self] in
      guard let self else { return }
      let bright = UIScreen.main.brightness
      do {
        let id = try await self.run(s)
        self.phase = .done(id)
        self.announcer.say("完成", .success)
      } catch is CancellationError {
        self.camera.stop()
        self.phase = .idle
      } catch {
        self.camera.stop()
        self.phase = .failed(error.localizedDescription)
        self.announcer.say(error.localizedDescription, .error)
      }
      self.progress = 0
      if UIScreen.main.brightness < 0.05 { UIScreen.main.brightness = max(bright, 0.2) }
      UIApplication.shared.isIdleTimerDisabled = false
    }
  }

  /// Ends the exposure and makes a picture of what is there.
  func finishNow() { stops = true }

  func cancel() { task?.cancel() }

  func reset() { if !phase.isBusy { phase = .idle } }

  private func background<T>(_ body: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in work.async { c.resume(with: Result { try autoreleasepool { try body() } }) } }
  }

  private func pause(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9)) }

  // MARK: Course

  private struct Taken {
    var layer: StackLayer
    var kind: LensKind
    var facts: CameraController.Facts
    var attitude: Rotation
    var start: Double
    var iso: Float, shutter: Double
    var streaks: [Streak]
  }

  private func run(_ s: CaptureSettings) async throws -> UUID {
    guard await CameraController.authorize() else { throw EngineError.noAccess }
    guard ShotStore.freeSpace > 1_500_000_000 else { throw EngineError.captureFailed("儲存空間不足，至少需要 1.5 GB") }
    let flat = s.mode == .wholeSky
    if flat, s.waitsForBestTime, let place = places.place { try await waitForMilkyWay(s, place) }
    if flat { try await waitUntilFlat() } else { try await countDown(Int(s.delay)) }

    var shot = Shot(mode: s.mode)
    let folder = try ShotStore.shared.prepare(shot.id)
    var keepFolder = false
    defer { if !keepFolder { ShotStore.shared.delete(shot.id) } }

    var kinds = [s.lens]
    if flat {
      // The wide view first: it alone already makes a picture. Then the main lens, which gathers far more light, for the middle.
      kinds = LensKind.ultraWide.device == nil ? [.wide] : s.twoLenses ? [.ultraWide, .wide] : [.ultraWide]
    }
    shot.up = flat ? .top : motion.upInPicture
    previewUp = shot.up

    var taken: [Taken] = []
    for (n, kind) in kinds.enumerated() {
      let share = kinds.count == 1 ? 1.0 : (n == 0 ? 0.6 : 0.4)
      do {
        let t = try await take(kind, s, length: s.length * share, base: n == 0 ? 0 : 0.6, share: share, shot: &shot, folder: folder, isFirst: n == 0)
        taken.append(t)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // One good lens is better than nothing.
        if n == kinds.count - 1, taken.isEmpty { throw error }
        lastProblem = "\(kind.name)：\(error.localizedDescription)"
      }
      if stops { break }
      if flat, !motion.isFaceDown { break }
    }
    guard let first = taken.first else { throw EngineError.noStars }
    camera.stop()

    phase = .developing(taken.count > 1 ? "用星點接合兩顆鏡頭" : "沖洗照片")
    announcer.say("拍攝完成，正在沖洗。可以拿起手機了。", .success)
    let latitude = places.place?.latitude
    let start = s.mode.isNight ? Self.nightLook(s.mode) : Look.day
    let (layers, lens, rotation, joined) = try await background { [gpu] in try Self.join(gpu, taken, latitude: latitude, vignette: start.vignette) }
    if taken.count > 1, !joined { lastProblem = "兩顆鏡頭的星點對不上，只使用\(first.kind.name)" }

    shot.width = layers.width
    shot.height = layers.height
    shot.maskWidth = layers.mask?.width ?? 0
    shot.maskHeight = layers.mask?.height ?? 0
    (shot.hasSky, shot.hasGround, shot.hasTrails) = (layers.sky != nil, layers.ground != nil, layers.trails != nil)
    shot.noise = layers.noise
    shot.isFlat = layers.isFlat
    shot.lenses = joined ? taken.map(\.kind) : [first.kind]
    shot.frames = (joined ? taken : [first]).reduce(0) { $0 + $1.layer.frames }
    shot.shutter = first.shutter
    shot.iso = first.iso
    shot.seconds = (joined ? taken : [first]).reduce(0) { $0 + Double($1.layer.frames) * $1.shutter }
    shot.margin = first.layer.margin
    shot.lens = lens
    shot.rotation = rotation
    shot.meteors = taken.flatMap(\.streaks)

    phase = .developing("沖洗照片")
    let result = shot
    let done = try await background { [gpu] () -> (Shot, CGImage) in
      var out = result
      (out.look, out.gradient) = Renderer.automatic(layers, start: start)
      try ShotStore.shared.save(layers, for: out)
      let small = Exporter.crop(try Renderer(gpu).image(layers, out.look, out.gradient, step: 4), out.margin / 4)
      try Exporter.write(small, to: ShotStore.shared.thumbnail(out.id), type: .jpeg, up: out.up, shot: nil, quality: 0.85)
      try ShotStore.shared.save(out)
      return (out, small)
    }
    keepFolder = true
    preview = done.1
    if s.savesToPhotos {
      do {
        let url = try await background { [gpu] in try Exporter(gpu: gpu).export(done.0, layers, as: .heic) }
        try await Exporter.saveToPhotos(url)
        try? FileManager.default.removeItem(at: url)
      } catch { lastProblem = "照片已留在 App 裡，但存到「照片」失敗：\(error.localizedDescription)" }
    }
    return shot.id
  }

  nonisolated static func nightLook(_ mode: CaptureMode) -> Look {
    var l = Look()
    l.vignette = 0.6
    if mode == .starTrails {
      l.structure = 0.2
      l.gradient = 0.6
    }
    return l
  }

  private func waitForMilkyWay(_ s: CaptureSettings, _ place: Astro.Place) async throws {
    let plan = NightPlan(date: Date(), place: place)
    guard let window = plan.milkyWay, let best = plan.best, window.end > Date() else { return }
    // The highest moment in the middle of the exposure, but wholly inside the good hours.
    let latest = max(window.start, window.end.addingTimeInterval(-s.length))
    let begin = min(max(best.time.addingTimeInterval(-s.length / 2), window.start), latest)
    guard begin > Date() else { return }
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_TW")
    f.dateFormat = "H 點 mm 分"
    announcer.say("會在\(f.string(from: begin))自動開始。")
    phase = .waitingForTime(begin)
    while Date() < begin, !stops {
      try await pause(1)
      if motion.isFaceDown { UIScreen.main.brightness = 0 }
    }
    stops = false
  }

  private func waitUntilFlat() async throws {
    phase = .waitingForFlat
    while true {
      while !(motion.isFaceDown && motion.isStill) {
        try Task.checkCancellation()
        try await pause(0.2)
      }
      announcer.say("已經放好，三秒後開始。", .success)
      var ok = true
      for n in stride(from: 3, to: 0, by: -1) {
        phase = .countdown(n)
        try await pause(1)
        // Speaking makes the phone tremble; only lifting it counts here.
        if !motion.isFaceDown { ok = false; break }
      }
      if ok {
        UIScreen.main.brightness = 0
        return
      }
      phase = .waitingForFlat
    }
  }

  private func countDown(_ seconds: Int) async throws {
    for n in stride(from: seconds, to: 0, by: -1) {
      phase = .countdown(n)
      try await pause(1)
    }
  }

  // MARK: One lens

  private func take(_ kind: LensKind, _ s: CaptureSettings, length: Double, base: Double, share: Double, shot: inout Shot, folder: URL, isFirst: Bool) async throws -> Taken {
    lensName = kind.name
    phase = .preparing("啟動\(kind.name)")
    let facts = try await camera.use(kind)
    let raw = s.mode.usesRAW && facts.hasRAW
    if s.mode.usesRAW, !facts.hasRAW { lastProblem = "\(kind.name)不支援 RAW，改用影片畫面，雜訊會比較多" }
    let shutter = min(max(s.shutter ?? (s.mode.isNight ? facts.maxExposure : 1.0 / 15), facts.minExposure), facts.maxExposure)
    try await camera.whiteBalance(kelvin: s.mode.isNight ? s.kelvin : 5200)

    var scale = SensorScale()
    if !raw { scale.gains = SIMD3(1, 1, 1) }
    var iso = min(s.iso ?? 3200, facts.isoRange.upperBound)
    let source = Source(camera: camera, raw: raw)

    if s.mode.isNight {
      try await camera.expose(seconds: shutter, iso: iso)
      if raw {
        let first = try await camera.capture(dng: true)
        if let i = first.info { scale = SensorScale(i) }
      }
      if facts.canFocus {
        if let fixed = s.focus { try await camera.focus(fixed) } else { try await focusOnStars(kind, source, scale, facts) }
      }
      if s.iso == nil {
        phase = .preparing("測量天空亮度")
        let f = try await source.fresh()
        let sky = try await background { [gpu] () -> Float in
          let w = try WarmUp(gpu, width: f.width, height: f.height, scale: scale, frames: 1)
          try w.add(f)
          return try w.finish().background
        }
        // Whole stops only, so that dark frames taken earlier fit.
        let wish = ExposureMath.suggestedISO(background: sky, iso: iso, range: facts.isoRange)
        iso = min(max(100 * pow(2, log2(wish / 100).rounded()), facts.isoRange.lowerBound), facts.isoRange.upperBound)
        try await camera.expose(seconds: shutter, iso: iso)
      }
    } else {
      if let v = s.iso { iso = v } else { iso = facts.isoRange.lowerBound }
      try await camera.expose(seconds: shutter, iso: iso)
      if let f = s.focus { try await camera.focus(f) }
    }

    // Warm-up.
    phase = .preparing("分析天空")
    let count = s.mode.isNight ? 8 : 1
    var warm: WarmUp?
    for _ in 0..<count {
      let f = warm == nil ? try await source.fresh() : try await source.next(), fixed = scale, old = warm
      warm = try await background { [gpu] in
        let w = try old ?? WarmUp(gpu, width: f.width, height: f.height, scale: fixed, frames: count)
        try w.add(f)
        return w
      }
    }
    let flat = s.mode == .wholeSky, up = shot.up, wantsGround = s.options.ground
    let sample = try await source.next(), warmed = warm!
    let found = try await background { try warmed.finish() }
    warm = nil
    if s.options.align, found.stars.stars.count < 6 { throw EngineError.noStars }
    let mask = wantsGround ? try await background { () -> Plane? in
      let small = found.luminance.binned(8)
      return flat ? Horizon.obstructions(small) : Horizon.detect(small, up: up)
    } : nil

    let told = Lens(horizontalFieldOfView: facts.fieldOfView, width: sample.width, height: sample.height)
    let known = LensMemory.load(kind, told), fixed = scale, options = s.options, exposure = iso
    let engine = try await background { [gpu] in
      try StackEngine(gpu, width: sample.width, height: sample.height, lens: known, told: told, scale: fixed, options: options, mask: mask, bad: found.bad,
                      dark: s.usesDark && raw ? DarkLibrary.load(gpu, kind, exposure, shutter, count: sample.width * sample.height) : nil)
    }

    // Stack.
    let attitude = motion.cameraToWorld, start = sample.time, up0 = shot.up
    var film: TimeLapseWriter?
    if s.makesTimeLapse, isFirst, !flat { film = try? TimeLapseWriter(url: folder.appendingPathComponent("timelapse.mov"), width: sample.width / 2, height: sample.height / 2, up: up0) }
    var filmLook: (Look, StarCore.Gradient)?
    phase = .capturing
    if isFirst { announcer.say("開始拍攝，大約\(Self.spoken(s.length))。", .success) }
    source.ahead = s.interval > shutter ? 1 : 2
    source.wantsDNG = s.keepsRAW || s.mode == .meteor
    var streaks: [Streak] = [], older: (Int, Data)?, index = 0, liftedSince: Date?, lastPreview = Date.distantPast, failuresInARow = 0
    let began = Date(), endless = length <= 0

    while !stops, endless || Date().timeIntervalSince(began) < length {
      try Task.checkCancellation()
      if flat {
        if motion.isFaceDown { liftedSince = nil } else { liftedSince = liftedSince ?? Date() }
        if let t = liftedSince, Date().timeIntervalSince(t) > 1.2 { stops = true; break }
      }
      if ProcessInfo.processInfo.thermalState == .critical { lastProblem = "手機太熱，提早結束"; break }
      UIDevice.current.isBatteryMonitoringEnabled = true
      if (0..<0.04).contains(UIDevice.current.batteryLevel) { lastProblem = "電量不足，提早結束"; stops = true; break }

      let round = Date()
      let frame: SensorFrame
      do {
        frame = try await source.next()
        failuresInARow = 0
      } catch {
        // A call or another app may take the camera away for a moment.
        failuresInARow += 1
        if failuresInARow > 5 { if engine.accepted < 3 { throw error }; lastProblem = "相機中斷，提早結束"; break }
        try await pause(0.5)
        continue
      }
      // A push of the phone would leave its trace.
      let events = try await background { try engine.add(frame) }
      if let d = frame.dng {
        if s.keepsRAW { try? d.write(to: folder.appendingPathComponent(String(format: "frame-%04d.dng", index))) }
        if let o = older { for e in events where e.frame == o.0 { try? o.1.write(to: folder.appendingPathComponent(String(format: "meteor-%04d.dng", e.frame))) } }
        older = (index, d)
      }
      streaks += events.map(\.streak)
      meteorCount = streaks.count
      index += 1
      (accepted, rejected, stars) = (engine.accepted, engine.rejected, engine.starCount)
      let gone = Date().timeIntervalSince(began)
      remaining = endless ? gone : max(0, length - gone) + (isFirst && share < 1 ? s.length * 0.4 : 0)
      progress = endless ? 0 : base + share * min(1, gone / length)

      if let film {
        let look = filmLook, night = s.mode.isNight, mode = s.mode
        filmLook = try await background { [gpu] in
          let l = Layers(mode == .starTrails ? try engine.layer() : try engine.lastFrame())
          let (a, b) = look ?? Renderer.automatic(l, start: night ? Self.nightLook(mode) : .day)
          film.add(try Renderer(gpu).image(l, a, b, step: 2))
          return (a, b)
        }
      }
      // Nobody sees the screen while it lies in the grass.
      if !motion.isFaceDown, Date().timeIntervalSince(lastPreview) > (index < 10 ? 2 : 6) {
        lastPreview = Date()
        let mode = s.mode
        preview = try await background { [gpu] in
          let l = Layers(try engine.layer())
          let (a, b) = Renderer.automatic(l, start: mode.isNight ? Self.nightLook(mode) : .day)
          return try Renderer(gpu).image(l, a, b, step: 4)
        }
      }
      if s.interval > shutter { try await pause(s.interval - Date().timeIntervalSince(round)) }
    }
    source.stop()
    streaks += engine.finishMeteors().map(\.streak)
    if let film, await !film.finish() { try? FileManager.default.removeItem(at: film.url) }
    guard engine.accepted > 0 else { throw EngineError.noStars }
    if engine.accepted > 60 { LensMemory.save(kind, engine.lens) }
    let layer = try await background { try engine.layer() }
    return Taken(layer: layer, kind: kind, facts: facts, attitude: attitude, start: start, iso: iso, shutter: shutter, streaks: streaks)
  }

  nonisolated static func spoken(_ seconds: Double) -> String { seconds <= 0 ? "到你停止為止" : seconds < 90 ? "\(Int(seconds)) 秒" : "\(Int((seconds / 60).rounded())) 分鐘" }

  private func focusOnStars(_ kind: LensKind, _ source: Source, _ scale: SensorScale, _ facts: CameraController.Facts) async throws {
    phase = .preparing("用星點對焦")
    let key = "focus-\(kind.rawValue)"
    let before = UserDefaults.standard.object(forKey: key) as? Float
    var sweep = FocusSweep()
    func measure(_ p: Float) async throws {
      try await camera.focus(p)
      let f = try await source.fresh()
      let field = try await background { [gpu] () -> StarField in
        let w = try WarmUp(gpu, width: f.width, height: f.height, scale: scale, frames: 1)
        try w.add(f)
        return try w.finish().stars
      }
      if let r = field.medianHFR { sweep.add(.init(position: p, hfr: r, count: field.stars.count)) }
    }
    for p in FocusSweep.coarse { try await measure(p) }
    for p in sweep.fine { try await measure(p) }
    if let best = sweep.best {
      UserDefaults.standard.set(best, forKey: key)
      try await camera.focus(best)
    } else {
      try await camera.focus(before ?? 1)
    }
  }

  // MARK: Two lenses to one sky

  nonisolated private static func join(_ gpu: GPU, _ taken: [Taken], latitude: Double?, vignette: Float) throws -> (Layers, Lens, Rotation, Bool) {
    let first = taken[0]
    let alone = Layers(first.layer)
    guard taken.count > 1, taken.allSatisfy({ $0.layer.sky != nil }) else { return (alone, first.layer.lens, first.attitude, false) }
    let solution = Mosaic.solve(taken.map { ($0.layer.stars, $0.layer.lens, $0.attitude, $0.start - first.start) }, latitude: latitude)
    guard solution.joined.allSatisfy({ $0 }), solution.error < 3 else { return (alone, solution.lenses[0], first.attitude, false) }

    let panels = taken.map { t -> MosaicPanel in
      let s = t.layer.sky!.small(16)
      // What a lens is worth: light per pixel, which grows with the area of the opening, and the time.
      let quality = Float(pow(1 / Double(t.facts.aperture), 2)) * Float(t.layer.frames) * Float(t.shutter) * (t.kind == .ultraWide ? 0.25 : 1)
      return MosaicPanel(sky: t.layer.sky!, ground: t.layer.ground, coverage: s.coverage, mask: t.layer.ground == nil ? nil : t.layer.mask, small: s.image, stars: t.layer.stars,
                         lens: t.layer.lens, attitude: t.attitude, time: t.start - first.start, quality: quality)
    }
    let (w, h) = Mosaic.size(.camera, solution.lenses[0], solution.rotations[0]), k = 8
    let sky = try HalfImage(gpu, width: w, height: h), hasGround = panels.contains { $0.ground != nil }
    let ground = hasGround ? try HalfImage(gpu, width: w, height: h) : nil
    var mask = Plane(width: w / k, height: h / k)
    let sp = sky.pixels, gp = ground?.pixels, mw = w / k, mh = h / k
    mask.data.withUnsafeMutableBufferPointer { buffer in
      let m = buffer.baseAddress!
      Mosaic.render(panels, solution, projection: .camera, latitude: latitude, vignette: vignette) { y, row in
        for x in 0..<w {
          sp[y * w + x] = SIMD4(Float16(row.sky[x * 4]), Float16(row.sky[x * 4 + 1]), Float16(row.sky[x * 4 + 2]), Float16(row.sky[x * 4 + 3]))
          gp?[y * w + x] = SIMD4(Float16(row.ground[x * 4]), Float16(row.ground[x * 4 + 1]), Float16(row.ground[x * 4 + 2]), Float16(row.ground[x * 4 + 3]))
        }
        if y % k == k / 2, y / k < mh { for x in 0..<mw { m[(y / k) * mw + x] = row.mask[x * k + k / 2] } }
      }
    }
    return (Layers(width: w, height: h, sky: sky, ground: ground, trails: nil, mask: hasGround ? mask : nil, noise: first.layer.noise, isFlat: true), solution.lenses[0], solution.rotations[0], true)
  }

  // MARK: Dark frames

  /// With the lens covered, for each ISO that the automatic uses.
  func takeDarks(_ kind: LensKind, isos: [Float] = [1600, 3200, 6400], frames: Int = 16) {
    guard !phase.isBusy else { return }
    stops = false
    phase = .preparing("拍攝暗場")
    UIApplication.shared.isIdleTimerDisabled = true
    task = Task { [weak self] in
      guard let self else { return }
      do {
        guard await CameraController.authorize() else { throw EngineError.noAccess }
        let facts = try await self.camera.use(kind)
        guard facts.hasRAW else { throw EngineError.noRAW }
        let source = Source(camera: self.camera, raw: true)
        for (n, wish) in isos.enumerated() where facts.isoRange.contains(wish) {
          try await self.camera.expose(seconds: facts.maxExposure, iso: wish)
          let info = try await self.camera.capture(dng: true).info
          let scale = info.map { SensorScale($0) } ?? SensorScale()
          var warm: WarmUp?
          for k in 0..<frames {
            try Task.checkCancellation()
            let f = try await source.next(), old = warm
            warm = try await self.background { [gpu = self.gpu] in
              let w = try old ?? WarmUp(gpu, width: f.width, height: f.height, scale: scale, frames: frames)
              try w.add(f)
              return w
            }
            self.phase = .preparing("暗場 ISO \(Int(wish))：\(k + 1)／\(frames)")
            self.progress = (Double(n) + Double(k + 1) / Double(frames)) / Double(isos.count)
          }
          let done = warm!
          try await self.background { try DarkLibrary.save(done.finishDark(), kind, wish, facts.maxExposure) }
        }
        source.stop()
        self.phase = .idle
        self.announcer.say("暗場完成", .success)
      } catch is CancellationError {
        self.phase = .idle
      } catch {
        self.phase = .failed(error.localizedDescription)
      }
      self.camera.stop()
      self.progress = 0
      UIApplication.shared.isIdleTimerDisabled = false
    }
  }
}

/// Hands out one frame after the other. During a stack two raw exposures are always under way, so that the sensor does not rest while the last
/// frame is worked on; it does not run ahead any further either.
@MainActor
final class Source {
  var wantsDNG = false
  /// Exposures under way at the same time. One while focus and ISO still change: the next one would have the old values.
  var ahead = 1
  private let camera: CameraController
  private let raw: Bool
  private var pending: [Task<SensorFrame, Error>] = []
  private var video: AsyncStream<SensorFrame>.Iterator?
  private var lastTime = -1.0

  init(camera: CameraController, raw: Bool) {
    self.camera = camera
    self.raw = raw
  }

  func next() async throws -> SensorFrame {
    if !raw {
      if video == nil { video = camera.videoFrames().makeAsyncIterator() }
      var iterator = video!
      let f = await iterator.next()
      video = iterator
      guard let f else { throw EngineError.captureFailed("影片中斷") }
      return f
    }
    while true {
      while pending.count < ahead {
        let dng = wantsDNG, camera = camera
        pending.append(Task { try await camera.capture(dng: dng).frame })
      }
      let f = try await pending.removeFirst().value
      // The same exposure twice would be no new light.
      if f.time > lastTime {
        lastTime = f.time
        return f
      }
    }
  }

  /// A frame that was begun after the camera has been changed: up to two older ones wait in the video.
  func fresh() async throws -> SensorFrame {
    if !raw, video != nil { for _ in 0..<2 { _ = try await next() } }
    return try await next()
  }

  func stop() {
    pending.forEach { $0.cancel() }
    pending = []
    video = nil
  }
}
