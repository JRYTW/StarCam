// A night with a phone, without the phone: makes raw frames with the noise of a real sensor, and stacks them with the same code
// as the app: a phone on its face under a dark sky, first with the ultra-wide lens, then with the main one.
// `StarSim OUT [frames per lens]` writes the pictures and prints what was measured.
import Foundation
import StarCore

struct Random {
  var s: UInt64
  init(_ seed: UInt64) { s = seed &* 0x9E3779B97F4A7C15 | 1 }
  mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s &* 0x2545F4914F6CDD1D }
  mutating func unit() -> Double { Double(next() >> 11) / 9007199254740992 }
  mutating func normal() -> Double { (-2 * log(max(unit(), 1e-300))).squareRoot() * cos(2 * .pi * unit()) }
  mutating func poisson(_ m: Double) -> Double {
    if m > 25 { return max(0, (m + m.squareRoot() * normal()).rounded()) }
    let l = exp(-m)
    var k = 0.0, p = unit()
    while p > l { k += 1; p *= unit() }
    return k
  }
}

func hash(_ x: Int, _ y: Int) -> Double { var r = Random(UInt64(bitPattern: Int64(x &* 73856093 ^ y &* 19349663)) &+ 77); _ = r.next(); return r.unit() }
func smoothNoise(_ x: Double, _ y: Double) -> Double {
  let i = Int(x.rounded(.down)), j = Int(y.rounded(.down)), u = x - Double(i), v = y - Double(j)
  let a = u * u * (3 - 2 * u), b = v * v * (3 - 2 * v)
  return (hash(i, j) * (1 - a) + hash(i + 1, j) * a) * (1 - b) + (hash(i, j + 1) * (1 - a) + hash(i + 1, j + 1) * a) * b
}
func clouds(_ x: Double, _ y: Double) -> Double { (0..<5).reduce(0.0) { $0 + smoothNoise(x * pow(2, Double($1)), y * pow(2, Double($1))) / pow(2, Double($1) + 1) } }

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "sim-out"
let frames = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 60
let W = 1344, H = 1008
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

/// One frame here stands for this many real ones of a second each, to keep the run short.
let together = 4.0
let full = 1000.0, readNoise = 1.6 * together.squareRoot(), latitude = 24.0

struct Camera {
  var name: String
  var lens: Lens
  /// Electrons per pixel and second from the dark sky, and the light of a star against the main lens.
  var sky: Double, star: Double
  var hot: [(Int, Int, Double)]
  var seed: UInt64
  /// What the app knows before the first star: the angle of view, not the distortion.
  var nominal: Lens
}
var rng = Random(4)
func hotPixels() -> [(Int, Int, Double)] { (0..<400).map { _ in (Int(rng.unit() * Double(W)), Int(rng.unit() * Double(H)), 8 + 120 * pow(rng.unit(), 3)) } }
let ultra = Camera(name: "ultra-wide", lens: Lens(focal: 512, k1: -0.045, k2: 0.004, width: W, height: H), sky: 0.15, star: 0.15 / 0.85 / pow(930 / 512.0, 2), hot: hotPixels(), seed: 1,
                   nominal: Lens(horizontalFieldOfView: 106, width: W, height: H))
let main = Camera(name: "main", lens: Lens(focal: 930, k1: -0.02, width: W, height: H), sky: 0.85, star: 1, hot: hotPixels(), seed: 2,
                  nominal: Lens(horizontalFieldOfView: 72, width: W, height: H))

// The phone lies on its face, its top to the north-east, a little tilted by the bump of the camera.
let attitude = Rotation(vector: SIMD3(0.03, -0.02, 0)).after(Rotation(vector: SIMD3(0, 0, 0.8))).after(Rotation(x: [0, 1, 0], y: [-1, 0, 0], z: [0, 0, 1]))
func skyTurn(_ t: Double) -> Rotation { let a = latitude * .pi / 180; return Rotation(vector: SIMD3(cos(a), 0, sin(a)) * (-7.2921e-5 * t)) }

/// Brightness of the Milky Way in a direction, from a map of the sky around the zenith.
let mapSize = 1800
var map = Plane(width: mapSize, height: mapSize)
for y in 0..<mapSize {
  for x in 0..<mapSize {
    let u = (Double(x) / Double(mapSize) - 0.5) * 2, v = (Double(y) / Double(mapSize) - 0.5) * 2
    let along = u * 0.45 + v * 0.893, across = u * 0.893 - v * 0.45 + 0.03 * sin(along * 5) - 0.08
    let bulge = exp(-pow((along - 0.42) / 0.3, 2)), width = 0.085 + 0.05 * bulge
    let glow = exp(-pow(across / width, 2)) * (0.5 + 0.9 * bulge)
    let dust = max(0, clouds(across * 22 + 20, along * 9 + 9) - 0.40) * 3.4 * exp(-pow((across + 0.012) / 0.045, 2))
    map[x, y] = Float(glow * max(0.12, 1 - dust) * (0.7 + 0.6 * clouds(u * 16 + 5, v * 16 + 3)))
  }
}
func milkyWay(_ d: SIMD3<Double>) -> Double {
  guard d.z > -0.2 else { return 0 }
  let k = 0.5 / (1 + d.z) * 1.9
  return Double(Resample.linear(map, Float((0.5 + d.x * k * 0.55) * Double(mapSize)), Float((0.5 + d.y * k * 0.55) * Double(mapSize))))
}
struct Sun { var d: SIMD3<Double>, e: Double, color: SIMD3<Double> }
var suns: [Sun] = []
while suns.count < 16000 {
  let z = rng.unit() * 1.05 - 0.05, a = rng.unit() * 2 * .pi, r = (1 - z * z).squareRoot(), d = SIMD3(r * cos(a), r * sin(a), z)
  guard rng.unit() < 0.35 + 0.65 * milkyWay(d) else { continue }
  let t = rng.unit()
  suns.append(Sun(d: d, e: min(9 * pow(rng.unit(), -1 / 0.9), 60000), color: SIMD3(0.75 + 0.5 * t, 1, 1.25 - 0.5 * t)))
}
/// How high the trees reach at each azimuth, in degrees.
func trees(_ d: SIMD3<Double>) -> Bool {
  let az = atan2(-d.y, d.x), alt = asin(d.z) * 180 / .pi
  return alt < 24 + 22 * exp(-pow((az - 0.4) / 0.5, 2)) + 14 * (clouds(az * 9 + 40, 2) - 0.5) + 5 * (clouds(az * 50 + 90, 5) - 0.5)
}

func expose(_ c: Camera, _ n: Int, _ time: Double) -> Plane {
  var r = Random(c.seed * 100000 + UInt64(10000 + n))
  let toWorld = attitude, turn = skyTurn(time), back = turn.inverse, toCamera = attitude.inverse
  var light = [SIMD3<Float>](repeating: .zero, count: W * H), open = [Bool](repeating: true, count: W * H)
  for y in 0..<H {
    for x in 0..<W {
      let u = (Double(x) - Double(W - 1) / 2) / Double(W), v = (Double(y) - Double(H - 1) / 2) / Double(W)
      let world = toWorld(c.lens.ray(Double(x), Double(y)))
      var e: SIMD3<Double>
      if trees(world) {
        open[y * W + x] = false
        e = SIMD3(0.10, 0.13, 0.09)
      } else {
        let alt = asin(world.z), town = 0.9 * exp(-pow(alt / 0.75, 2)) * (0.4 + 0.6 * max(0, world.y))
        e = SIMD3(0.85, 1, 1.05) + SIMD3(1.05, 0.92, 0.82) * (1.35 * milkyWay(back(world))) + SIMD3(1.25, 1.0, 0.6) * town
      }
      light[y * W + x] = SIMD3<Float>(SIMD3<Double>(e * (c.sky * together / pow(1 + (u * u + v * v) * 0.9, 2))))
    }
  }
  func dot(_ x: Double, _ y: Double, _ e: SIMD3<Double>, _ s: Double) {
    let i0 = Int(x.rounded()), j0 = Int(y.rounded())
    guard i0 > 4, j0 > 4, i0 < W - 5, j0 < H - 5, open[j0 * W + i0] else { return }
    for j in (j0 - 4)...(j0 + 4) {
      for i in (i0 - 4)...(i0 + 4) {
        let d = pow(Double(i) - x, 2) + pow(Double(j) - y, 2)
        light[j * W + i] += SIMD3<Float>(SIMD3<Double>(e * (exp(-d / (2 * s * s)) / (2 * .pi * s * s))))
      }
    }
  }
  for s in suns { if let p = c.lens.pixel(toCamera(turn(s.d))) { dot(p.x, p.y, s.color * (s.e * c.star * together * (0.95 + 0.1 * r.unit())), 0.95) } }
  // A satellite crosses in three frames, another in the very first one.
  if (20...22).contains(n) || n == 0 { let k = max(0, n - 20); for s in 0..<140 { dot(300 + Double(k * 145 + s), 300 + 0.3 * Double(k * 145 + s), SIMD3(repeating: 70), 1) } }
  if n == 33 { for s in 0..<130 { dot(700 + 0.8 * Double(s), 350 + 0.6 * Double(s), SIMD3(0.8, 1.2, 0.9) * (90 * sin(Double(s) / 130 * .pi)), 1.1) } }
  let filter = SIMD3<Float>(0.5, 1, 0.6)
  var raw = Plane(width: W, height: H)
  for y in 0..<H {
    for x in 0..<W {
      let c = light[y * W + x] * filter
      let mean = (y & 1 == 0) ? (x & 1 == 0 ? c.x : c.y) : (x & 1 == 0 ? c.y : c.z)
      raw[x, y] = Float(((r.poisson(Double(max(0, mean))) + readNoise * r.normal()) / full * 3567).rounded() / 3567)
    }
  }
  for p in c.hot { raw[p.0, p.1] += Float(p.2 / full) }
  return raw
}

func develop(_ raw: Plane, bad: [Bool]? = nil) -> RGBImage {
  var raw = raw
  if let bad { Demosaic.repair(&raw, bad) }
  Demosaic.removeHotPixels(&raw, threshold: Float(9 * readNoise / full))
  for y in 0..<H { for x in 0..<W { raw[x, y] *= (y & 1 == 0) ? (x & 1 == 0 ? 2 : 1) : (x & 1 == 0 ? 1 : 1 / 0.6) } }
  return Demosaic.malvar(raw, pattern: .rggb)
}

/// Hides the steps of eight bits in a dark sky, as in the shaders.
func grain(_ x: Int, _ y: Int) -> Float {
  let a = Float(x) * 0.06711056 + Float(y) * 0.00583715, b = 52.9829189 * (a - a.rounded(.down))
  return b - b.rounded(.down) - 0.5
}

func png(_ name: String, _ p: [SIMD3<Float>], _ w: Int, _ h: Int) throws {
  var body = Data()
  for y in 0..<h { body.append(0); for x in 0..<w { let c = p[y * w + x]; body.append(contentsOf: [c.x, c.y, c.z].map { UInt8(max(0, min(255, $0 * 255 + 0.5 + grain(x, y)))) }) } }
  let table = (0..<256).map { i -> UInt32 in (0..<8).reduce(UInt32(i)) { c, _ in c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1 } }
  func be(_ v: UInt32) -> Data { withUnsafeBytes(of: v.bigEndian) { Data($0) } }
  func chunk(_ t: String, _ d: Data) -> Data {
    let td = Data(t.utf8) + d
    return be(UInt32(d.count)) + td + be(~td.reduce(~UInt32(0)) { table[Int(($0 ^ UInt32($1)) & 255)] ^ ($0 >> 8) })
  }
  var z = Data([0x78, 1]), at = 0
  let bytes = [UInt8](body)
  while at < bytes.count {
    let n = min(65535, bytes.count - at)
    z.append(contentsOf: [at + n == bytes.count ? 1 : 0, UInt8(n & 255), UInt8(n >> 8), UInt8(~n & 255), UInt8((~n >> 8) & 255)])
    z.append(contentsOf: bytes[at..<(at + n)])
    at += n
  }
  var a: UInt32 = 1, b: UInt32 = 0
  for v in bytes { a = (a + UInt32(v)) % 65521; b = (b + a) % 65521 }
  z += be(b << 16 | a)
  let head = be(UInt32(w)) + be(UInt32(h)) + Data([8, 2, 0, 0, 0])
  try (Data([137, 80, 78, 71, 13, 10, 26, 10]) + chunk("IHDR", head) + chunk("IDAT", z) + chunk("IEND", Data())).write(to: URL(fileURLWithPath: out + "/" + name))
}

func finish(_ name: String, _ s: StackResult) throws {
  var look = Look()
  look.vignette = 0.6
  let g = Gradient.fit(s, look: look)
  look = Developer.autoStretch(Developer.compose(s, look: look, gradient: g).binned(4), mask: s.mask, look: look)
  let d = Developer.develop(s, look: look, gradient: g)
  try png(name, d.pixels, d.width, d.height)
}

struct Taken { var panel: MosaicPanel, result: StackResult, stars: [Star], trails: RGBImage, first: RGBImage }

func take(_ c: Camera, from start: Double) -> Taken {
  let began = Date(), lock = NSLock(), warmup = 8
  var f = [Plane?](repeating: nil, count: warmup), sum = Plane(width: W, height: H)
  DispatchQueue.concurrentPerform(iterations: warmup) { k in let p = expose(c, -1 - k, start); lock.lock(); f[k] = p; lock.unlock() }
  for p in f { for i in sum.data.indices { sum.data[i] += p!.data[i] / Float(warmup) } }
  let bad = Demosaic.weakHotPixels(mean: sum, frames: warmup, sigma: Float((readNoise * readNoise + c.sky * together).squareRoot() / full))
  let mask = Horizon.obstructions(develop(sum, bad: bad).luminance.binned(8))

  let aligner = Aligner(lens: c.nominal.scaled(by: 0.5)), meteors = MeteorDetector()
  var sky = MeanStack(width: W, height: H), ground = sky, trails = LightenStack(width: W, height: H)
  var errors: [Float] = [], verdicts: [String: Int] = [:], events: [MeteorDetector.Event] = [], stars: [Star] = [], count = 0, one: RGBImage?
  var n = 0
  while n < frames {
    let batch = min(12, frames - n), base = n
    var ready = [RGBImage?](repeating: nil, count: batch)
    DispatchQueue.concurrentPerform(iterations: batch) { k in
      let p = develop(expose(c, base + k, start + Double(base + k) * together), bad: bad)
      lock.lock(); ready[k] = p; lock.unlock()
    }
    for k in 0..<batch {
      let p = ready[k]!, luma = p.luminance.binned(2)
      if base + k == 1 { one = p }
      let field = StarDetector().detect(in: luma) { x, y in mask.map { Resample.mask($0, Float(x), Float(y), W / 2, H / 2) > 0.9 } ?? true }
      if base + k == 0 { stars = field.stars.map { Star(x: $0.x * 2 + 0.5, y: $0.y * 2 + 0.5, flux: $0.flux * 4, hfr: $0.hfr) } }
      let a = aligner.align(field, time: Double(base + k) * together)
      verdicts[a.verdict.rawValue, default: 0] += 1
      count += field.stars.count
      let warp = a.warp.scaled(by: 2)
      // Where stars of the reference really are now.
      let turn = attitude.inverse.after(skyTurn(start + Double(base + k) * together)).after(skyTurn(start).inverse).after(attitude)
      errors.append([(200.0, 300.0), (Double(W) - 200, 300), (500, 850), (900, 850), (672, 500)].compactMap { q -> Float? in
        guard let p = warp.apply(q.0, q.1), let r = c.lens.pixel(turn(c.lens.ray(q.0, q.1))) else { return nil }
        return Float(hypot(p.x - r.x, p.y - r.y)) }.max()!)
      events += meteors.add(luma, frame: base + k)
      let noise = NoiseModel(background: field.background, sigma: field.noise * 2), good = a.verdict.isGood
      DispatchQueue.concurrentPerform(iterations: 3) { j in
        if j == 0, good { sky.add(p, warp: warp, mask: mask, noise: noise) }
        if j == 1 { ground.add(p, noise: noise) }
        if j == 2 { trails.add(p) }
      }
    }
    n += batch
  }
  events += meteors.finish()
  let real = SkyWarp(lens: c.lens, rotation: .identity), end = SkyWarp(lens: c.lens, rotation: attitude.inverse.after(skyTurn(Double(frames) * together)).after(attitude))
  _ = real
  print("\(c.name): \(frames) frames, \(verdicts), \(count / frames) stars each, trees \(mask == nil ? "not seen" : "seen"), hot pixels \(c.hot.filter { bad[$0.1 * W + $0.0] }.count) of \(c.hot.count)")
  print(String(format: "  error against the truth: median %.2f px, worst %.2f px, last %.2f px; the sky moved %.0f px", Stats.median(errors), errors.max()!, errors.last!, end.largestShift))
  print(String(format: "  lens learnt: focal %.0f (true %.0f, told %.0f), k1 %.3f (true %.3f)", aligner.lens.focal * 2, c.lens.focal, c.nominal.focal, aligner.lens.k1, c.lens.k1))
  print("  worst frames: \(errors.enumerated().sorted { $0.element > $1.element }.prefix(6).map { "\($0.offset): \(String(format: "%.2f", $0.element))" })")
  print("  lines in one frame only: \(events.map(\.frame)) (satellite 0, meteor 33), \(Int(Date().timeIntervalSince(began))) s")
  var coverage = sky.weight.binned(8)
  for i in coverage.data.indices { coverage.data[i] /= Float(frames) }
  let lens = aligner.lens.scaled(by: 2)
  let panel = MosaicPanel(sky: sky.mean, ground: mask == nil ? nil : ground.mean, coverage: coverage, mask: mask, small: ground.mean.binned(8), stars: stars, lens: lens,
                          attitude: Rotation(vector: SIMD3(0.02, 0.03, -0.12)).after(attitude), time: start, quality: Float(c.sky))
  return Taken(panel: panel, result: StackResult(sky: sky, ground: ground, mask: mask), stars: stars, trails: trails.image, first: one!)
}

let began = Date()
let wide = take(ultra, from: 0)
let near = take(main, from: Double(frames) * together + 20)
let solution = Mosaic.solve([wide, near].map { ($0.stars, $0.panel.lens, $0.panel.attitude, $0.panel.time) }, latitude: latitude)
print("fusion: joined \(solution.joined), " + String(format: "error %.2f px, gain %.3f (true %.3f)", solution.error, solution.gains[1], ultra.sky / main.sky))
var jobs: [(String, StackResult)] = [
  ("1-one-frame.png", { var s = MeanStack(width: W, height: H); s.add(wide.first, noise: NoiseModel(background: 0, sigma: 1, kappa: 0)); return StackResult(ground: s) }()),
  ("2-ultra-wide.png", wide.result), ("3-main.png", near.result),
  ("6-trails.png", StackResult(ground: wide.result.ground, trails: wide.trails, mask: wide.result.mask)),
]
for p in Mosaic.Projection.allCases { jobs.append((p == .camera ? "4-whole-sky.png" : "5-star-chart.png", Mosaic.picture([wide.panel, near.panel], solution, projection: p, latitude: latitude, vignette: 0.6))) }
DispatchQueue.concurrentPerform(iterations: jobs.count) { i in try! finish(jobs[i].0, jobs[i].1) }
print(String(format: "all in %.0f s", Date().timeIntervalSince(began)))
