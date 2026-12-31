import Foundation
import Metal
import StarCore

/// One exposure as it comes from the camera, already copied out of the buffers of the system.
struct SensorFrame {
  enum Kind {
    case raw(pattern: BayerPattern)
    case video(chroma: MTLBuffer, chromaRow: Int)
  }
  var kind: Kind
  var data: MTLBuffer
  var width: Int, height: Int
  /// Values per row for raw, bytes per row for video.
  var row: Int
  /// Seconds on the clock of the camera.
  var time: Double
  var dng: Data?
}

/// What the numbers of a raw frame mean.
struct SensorScale: Codable {
  var black: [Float] = [528, 528, 528, 528]
  var white: Float = 4095
  var gains: SIMD3<Float> = SIMD3(2, 1, 1.8)
  var matrix: [Float] = Developer.identityMatrix

  init() {}

  init(_ i: DNGInfo) {
    let b = i.black.map { Float($0) }
    if b.count == 1 { black = Array(repeating: b[0], count: 4) } else if b.count >= 4 { black = Array(b.prefix(4)) }
    white = Float(i.white ?? 4095)
    gains = i.gains
    matrix = i.cameraToSRGB
  }

  var scale: Float { 1 / max(1, white - black[0]) }
}

struct StackOptions {
  /// Shift the stars onto each other.
  var align = true
  /// Keep the scenery apart, as it does not turn with the sky.
  var ground = false
  /// Keep the brightest value of each pixel.
  var trails = false
  /// Share of the old light that stays from frame to frame in the trails.
  var keep: Float = 1
  /// Leave out satellites and aeroplanes.
  var reject = true
  var meteors = false
}

/// The stack of one lens, finished.
struct StackLayer {
  var sky: HalfImage?
  var ground: HalfImage?
  var trails: HalfImage?
  var mask: Plane?
  var stars: [Star]
  var lens: Lens
  /// Of all frames that were good enough.
  var frames: Int
  /// Noise of a single frame.
  var noise: Float
  /// Pixels at the edge that not all frames have seen.
  var margin: Int
}

/// Takes the frames one after the other. Not safe for several threads: the director calls it from one queue.
final class StackEngine {
  let gpu: GPU
  let width: Int, height: Int
  let options: StackOptions
  private(set) var scale: SensorScale
  private(set) var accepted = 0, rejected = 0
  private(set) var lastVerdict: FrameVerdict = .accepted
  private(set) var starCount = 0
  private(set) var hfr: Float?
  private(set) var background: Float = 0
  private(set) var noise: Float = 0.001

  private let aligner: Aligner
  private let detector = StarDetector()
  private let meteors = MeteorDetector()
  private var mask: Plane?
  private var maskBuffer: MTLBuffer
  private var bad: MTLBuffer?
  private var dark: MTLBuffer?
  private let cfa: MTLBuffer, rgb: MTLBuffer, light: MTLBuffer
  private var skyMean: MTLBuffer?, skyVariance: MTLBuffer?, groundMean: MTLBuffer?, groundVariance: MTLBuffer?, trails: MTLBuffer?
  private var referenceStars: [Star] = []
  private var largestShift = 0.0
  private var none: MTLBuffer

  /// `lens` in pixels of the full frame, `told` what the maker says about it.
  init(_ gpu: GPU, width: Int, height: Int, lens: Lens, told: Lens, scale: SensorScale, options: StackOptions, mask: Plane?, bad: MTLBuffer?, dark: MTLBuffer?) throws {
    self.gpu = gpu
    self.width = width
    self.height = height
    self.options = options
    self.scale = scale
    self.mask = mask
    self.bad = bad
    self.dark = dark
    aligner = Aligner(lens: lens.scaled(by: 0.5), told: told.scaled(by: 0.5))
    let n = width * height
    none = try gpu.buffer(Float.self, 4)
    cfa = try gpu.buffer(Float16.self, n)
    rgb = try gpu.buffer(SIMD4<Float16>.self, n)
    light = try gpu.buffer(Float.self, (width / 2) * (height / 2))
    maskBuffer = try mask.map { try gpu.buffer($0.data) } ?? none
    if options.align {
      skyMean = try gpu.buffer(SIMD4<Float>.self, n)
      skyVariance = try gpu.buffer(Float.self, n)
    }
    // Without a horizon there is nothing that would have to stand still.
    if !options.align || (options.ground && mask != nil) || options.trails {
      groundMean = try gpu.buffer(SIMD4<Float>.self, n)
      groundVariance = try gpu.buffer(Float.self, n)
    }
    if options.trails { trails = try gpu.buffer(SIMD4<Float16>.self, n) }
  }

  var lens: Lens { aligner.lens.scaled(by: 2) }

  static func rawParams(_ f: SensorFrame, _ scale: SensorScale, pattern: BayerPattern, bad: Bool, dark: Bool, hot: Float, frames: Int = 1) -> RawParams {
    RawParams(size: SIMD4(UInt32(f.width), UInt32(f.height), UInt32(f.row), UInt32(frames)),
              pattern: SIMD4(UInt32(pattern.redX), UInt32(pattern.redY), bad ? 1 : 0, dark ? 1 : 0),
              black: SIMD4(scale.black[0], scale.black[1], scale.black[2], scale.black[3]),
              gain: SIMD4(scale.gains, scale.scale), hot: SIMD4(hot, 0, 0, 0))
  }

  /// Colours of a frame, and its brightness at half the size.
  static func develop(_ gpu: GPU, _ f: SensorFrame, _ scale: SensorScale, cfa: MTLBuffer, rgb: MTLBuffer, light: MTLBuffer, bad: MTLBuffer?, dark: MTLBuffer?, hot: Float, none: MTLBuffer) throws {
    try gpu.run { r in
      switch f.kind {
      case .raw(let pattern):
        let p = rawParams(f, scale, pattern: pattern, bad: bad != nil, dark: dark != nil, hot: hot)
        try r("prepare", f.width, f.height, .buffer(f.data), .buffer(cfa), .value(p), .buffer(bad ?? none), .buffer(dark ?? none))
        try r("demosaic", f.width, f.height, .buffer(cfa), .buffer(rgb), .value(p))
      case .video(let chroma, let chromaRow):
        try r("fromVideo", f.width, f.height, .buffer(f.data), .buffer(chroma), .buffer(rgb), .value(SIMD4<UInt32>(UInt32(f.width), UInt32(f.height), UInt32(f.row), UInt32(chromaRow))))
      }
      try r("halfLight", f.width / 2, f.height / 2, .buffer(rgb), .buffer(light), .value(SIMD4<UInt32>(UInt32(f.width), UInt32(f.height), 0, 0)))
    }
  }

  static func plane(_ b: MTLBuffer, _ width: Int, _ height: Int) -> Plane {
    let p = b.contents().bindMemory(to: Float.self, capacity: width * height)
    return Plane(width: width, height: height, data: Array(UnsafeBufferPointer(start: p, count: width * height)))
  }

  private func isSky(_ m: Plane) -> (Int, Int) -> Bool {
    let w = width / 2, h = height / 2
    return { x, y in Resample.mask(m, Float(x), Float(y), w, h) > 0.9 }
  }

  /// Returns the meteors that the frame before has shown.
  @discardableResult
  func add(_ f: SensorFrame) throws -> [MeteorDetector.Event] {
    guard f.width == width, f.height == height else { throw EngineError.captureFailed("畫面尺寸改變") }
    try Self.develop(gpu, f, scale, cfa: cfa, rgb: rgb, light: light, bad: bad, dark: dark, hot: max(9 * noise, 0.004), none: none)
    var warp: SkyWarp?
    var good = true
    var events: [MeteorDetector.Event] = []
    let needsStars = options.align || options.meteors
    if needsStars || accepted == 0 {
      let luma = Self.plane(light, width / 2, height / 2)
      let field = detector.detect(in: luma, usable: mask.map(isSky))
      starCount = field.stars.count
      hfr = field.medianHFR
      background = field.background
      // A pixel of the full frame is noisier than the mean of four; the interpolation has already smoothed it a little.
      noise = max(field.noise * 2, 1e-5)
      if options.meteors { events = meteors.add(luma, frame: accepted + rejected) }
      if options.align {
        let a = aligner.align(field, time: f.time)
        lastVerdict = a.verdict
        good = a.verdict.isGood
        warp = a.warp.scaled(by: 2)
        if a.verdict == .reference { referenceStars = field.stars.map { Star(x: $0.x * 2 + 0.5, y: $0.y * 2 + 0.5, flux: $0.flux * 4, peak: $0.peak, hfr: $0.hfr) } }
        if good { largestShift = max(largestShift, a.warp.largestShift * 2) }
      }
    }
    if good { accepted += 1 } else { rejected += 1 }

    let full = SIMD4<UInt32>(UInt32(width), UInt32(height), 0, 0)
    let kappa: Float = options.reject ? 3.5 : 0
    try gpu.run { r in
      if good, let skyMean, let skyVariance, let warp {
        let grid = WarpGrid(warp)
        let p = StackParams(size: SIMD4(UInt32(width), UInt32(height), UInt32(grid.columns), UInt32(grid.rows)),
                            mask: SIMD4(UInt32(mask?.width ?? 0), UInt32(mask?.height ?? 0), mask == nil ? 0 : 1, 1),
                            noise: SIMD4(background, noise, kappa, Float(WarpGrid.step)))
        try r("accumulateMean", width, height, .buffer(rgb), .buffer(skyMean), .buffer(skyVariance), .value(p), .buffer(try gpu.buffer(grid.nodes)), .buffer(maskBuffer))
      }
      if let groundMean, let groundVariance {
        let p = StackParams(size: full, mask: .zero, noise: SIMD4(background, noise, kappa, 1))
        try r("accumulateMean", width, height, .buffer(rgb), .buffer(groundMean), .buffer(groundVariance), .value(p), .buffer(none), .buffer(none))
      }
      if let trails {
        try r("accumulateMax", width, height, .buffer(rgb), .buffer(trails), .value(full), .value(SIMD4<Float>(accepted + rejected > 1 ? options.keep : 0, 0, 0, 0)))
      }
    }
    return events
  }

  func finishMeteors() -> [MeteorDetector.Event] { options.meteors ? meteors.finish() : [] }

  private var matrixRows: [SIMD4<Float>] {
    let m = scale.matrix
    return [SIMD4(m[0], m[1], m[2], 1 / Float(max(1, accepted))), SIMD4(m[3], m[4], m[5], 0), SIMD4(m[6], m[7], m[8], 0)]
  }

  /// The stack as it is now, in colours of the screen. The numbers of the engine stay as they are.
  func layer() throws -> StackLayer {
    let size = SIMD4<UInt32>(UInt32(width), UInt32(height), 0, 0)
    func packed(_ from: MTLBuffer?, _ kernel: String) throws -> HalfImage? {
      guard let from else { return nil }
      let out = try HalfImage(gpu, width: width, height: height)
      try gpu.run { r in try r(kernel, width, height, .buffer(from), .buffer(out.buffer), .value(size), .values(matrixRows)) }
      return out
    }
    return StackLayer(sky: try packed(skyMean, "pack"), ground: try packed(groundMean, "pack"), trails: try packed(trails, "packHalf"), mask: mask,
                      stars: referenceStars, lens: lens, frames: accepted, noise: noise, margin: min(Int(largestShift) + 2, width / 12))
  }

  /// The last frame alone, for a time lapse.
  func lastFrame() throws -> StackLayer {
    let out = try HalfImage(gpu, width: width, height: height)
    try gpu.run { r in try r("packHalf", width, height, .buffer(rgb), .buffer(out.buffer), .value(SIMD4<UInt32>(UInt32(width), UInt32(height), 0, 0)), .values(matrixRows)) }
    return StackLayer(ground: out, stars: [], lens: lens, frames: 1, noise: noise, margin: 0)
  }
}

/// The first frames of a lens. They are not stacked; they tell how bright the sky is, where trees stand in the way and which
/// pixels are always a little too bright.
final class WarmUp {
  struct Finding {
    var bad: MTLBuffer?
    var luminance: Plane
    var background: Float
    var stars: StarField
  }

  private let gpu: GPU
  private let scale: SensorScale
  private let sum: MTLBuffer
  private let width: Int, height: Int
  private let total: Int
  private var count = 0
  private var pattern = BayerPattern.rggb
  private let cfa: MTLBuffer, rgb: MTLBuffer, light: MTLBuffer, none: MTLBuffer
  private var luminance: Plane
  private var stars = StarField(stars: [])

  init(_ gpu: GPU, width: Int, height: Int, scale: SensorScale, frames: Int) throws {
    self.gpu = gpu
    self.scale = scale
    self.width = width
    self.height = height
    total = frames
    sum = try gpu.buffer(Float.self, width * height)
    memset(sum.contents(), 0, sum.length)
    cfa = try gpu.buffer(Float16.self, width * height)
    rgb = try gpu.buffer(SIMD4<Float16>.self, width * height)
    light = try gpu.buffer(Float.self, (width / 2) * (height / 2))
    none = try gpu.buffer(Float.self, 4)
    luminance = Plane(width: width / 2, height: height / 2)
  }

  func add(_ f: SensorFrame) throws {
    try StackEngine.develop(gpu, f, scale, cfa: cfa, rgb: rgb, light: light, bad: nil, dark: nil, hot: 0.02, none: none)
    let l = StackEngine.plane(light, width / 2, height / 2)
    for i in l.data.indices { luminance.data[i] += l.data[i] / Float(total) }
    if case .raw(let p) = f.kind {
      pattern = p
      try gpu.run { r in try r("sumRaw", width, height, .buffer(f.data), .buffer(sum), .value(StackEngine.rawParams(f, scale, pattern: p, bad: false, dark: false, hot: 0, frames: total))) }
      count += 1
    }
    stars = StarDetector().detect(in: l)
  }

  func finish() throws -> Finding {
    var bad: MTLBuffer?
    if count == total, count > 3 {
      let mean = StackEngine.plane(sum, width, height)
      // Neighbours of the same colour differ by the noise alone, nearly everywhere.
      var differences: [Float] = []
      for y in stride(from: height / 4, to: 3 * height / 4, by: 17) { for x in stride(from: width / 4, to: 3 * width / 4, by: 13) { differences.append(mean[x, y] - mean[x + 2, y]) } }
      let sigma = Stats.robust(differences).sigma / Float(2).squareRoot() * Float(count).squareRoot()
      bad = try gpu.buffer(Demosaic.weakHotPixels(mean: mean, frames: count, sigma: sigma).map { $0 ? UInt8(1) : 0 })
    }
    return Finding(bad: bad, luminance: luminance, background: stars.background, stars: stars)
  }

  /// The mean of dark frames, to be taken away from each frame later.
  func finishDark() -> [Float16] {
    let p = sum.contents().bindMemory(to: Float.self, capacity: width * height)
    return (0..<(width * height)).map { Float16(p[$0]) }
  }
}
