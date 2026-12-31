import CoreGraphics
import ImageIO
import StarCore
import XCTest
@testable import StarCam

/// The shaders must do the same as StarCore, whose algorithms have tests of their own.
final class EngineTests: XCTestCase {
  let gpu = GPU.shared!
  let w = 640, h = 480

  struct Dice: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
  }

  /// A raw frame of a sky that has turned by `shift` pixels, in the numbers of the sensor.
  func frame(_ shift: Double, time: Double, dice: inout Dice) throws -> SensorFrame {
    var places = Dice(s: 77)
    var light = [Float](repeating: 0.03, count: w * h)
    for _ in 0..<220 {
      let x = Double.random(in: 8..<Double(w - 8), using: &places) + shift, y = Double.random(in: 8..<Double(h - 8), using: &places), flux = Float.random(in: 0.05...0.6, using: &places)
      let cx = Int(x), cy = Int(y)
      for j in -4...4 { for i in -4...4 where (0..<w).contains(cx + i) && (0..<h).contains(cy + j) {
        let dx = Double(cx + i) - x, dy = Double(cy + j) - y
        light[(cy + j) * w + cx + i] += flux * Float(exp(-(dx * dx + dy * dy) / 2.6))
      } }
    }
    let b = try gpu.buffer(UInt16.self, w * h), p = b.contents().bindMemory(to: UInt16.self, capacity: w * h)
    for y in 0..<h { for x in 0..<w {
      let gain: Float = y & 1 == 0 ? (x & 1 == 0 ? 0.5 : 1) : (x & 1 == 0 ? 1 : 1 / 1.8)
      let noise = (0..<4).reduce(Float(0)) { s, _ in s + Float.random(in: -10...10, using: &dice) }
      p[y * w + x] = UInt16(max(0, min(4095, 528 + light[y * w + x] * gain * 3567 + noise)))
    } }
    return SensorFrame(kind: .raw(pattern: .rggb), data: b, width: w, height: h, row: w, time: time, dng: nil)
  }

  func testDemosaicIsTheSameAsInTheCore() throws {
    var dice = Dice(s: 5)
    let f = try frame(0, time: 0, dice: &dice), scale = SensorScale()
    let cfa = try gpu.buffer(Float16.self, w * h), rgb = try gpu.buffer(SIMD4<Float16>.self, w * h), light = try gpu.buffer(Float.self, w * h / 4), none = try gpu.buffer(Float.self, 4)
    try StackEngine.develop(gpu, f, scale, cfa: cfa, rgb: rgb, light: light, bad: nil, dark: nil, hot: 0, none: none)
    let raw = f.data.contents().bindMemory(to: UInt16.self, capacity: w * h), out = rgb.contents().bindMemory(to: SIMD4<Float16>.self, capacity: w * h)
    var plane = Plane(width: w, height: h)
    for y in 0..<h { for x in 0..<w { plane[x, y] = (Float(raw[y * w + x]) - 528) / 3567 * (y & 1 == 0 ? (x & 1 == 0 ? 2 : 1) : (x & 1 == 0 ? 1 : 1.8)) } }
    let core = Demosaic.malvar(plane, pattern: .rggb)
    var worst: Float = 0
    for y in 4..<(h - 4) { for x in 4..<(w - 4) {
      let c = SIMD4<Float>(out[y * w + x])
      worst = max(worst, abs(c.x - core.r[x, y]), abs(c.y - core.g[x, y]), abs(c.z - core.b[x, y]))
    } }
    XCTAssertLessThan(worst, 0.003)
  }

  func testStackFollowsTheStarsAndGetsCalmer() throws {
    var dice = Dice(s: 9)
    let lens = Lens(horizontalFieldOfView: 70, width: w, height: h)
    let engine = try StackEngine(gpu, width: w, height: h, lens: lens, told: lens, scale: SensorScale(), options: StackOptions(align: true), mask: nil, bad: nil, dark: nil)
    // Near the middle the sky moves by about focal × 7.3e-5 pixels a second.
    for i in 0..<16 { try engine.add(frame(Double(i) * 4 * 7.29e-5 * lens.focal, time: Double(i) * 4, dice: &dice)) }
    XCTAssertGreaterThanOrEqual(engine.accepted, 15)
    XCTAssertGreaterThan(engine.starCount, 80)
    func spread(_ i: HalfImage) -> Float {
      Stats.robust((0..<4000).map { k in let x = 60 + k % 500, y = 60 + (k * 37) % 360; return i.at(x, y).y - i.at(x + 1, y).y }).sigma
    }
    let one = spread(try engine.lastFrame().ground!), many = spread(try engine.layer().sky!)
    XCTAssertLessThan(many, one * 0.45)
  }

  func testPictureIsTheSameAsInTheCore() throws {
    var dice = Dice(s: 3)
    let sky = try HalfImage(gpu, width: w, height: h)
    var image = RGBImage(width: w, height: h)
    for y in 0..<h { for x in 0..<w {
      let v = 0.02 + 0.01 * exp(-pow(Float(x - y) / 90, 2)) + Float.random(in: -0.0008...0.0008, using: &dice) + ((x * 31 + y * 17) % 1741 == 0 ? 0.4 : 0)
      sky.pixels[y * w + x] = SIMD4(Float16(v), Float16(v * 0.95), Float16(v * 1.04), 1)
      let c = sky.at(x, y)
      (image.r[x, y], image.g[x, y], image.b[x, y]) = (c.x, c.y, c.z)
    } }
    let layers = Layers(width: w, height: h, sky: sky, ground: nil, trails: nil, mask: nil, noise: 0.0005, isFlat: true)
    let (look, gradient) = Renderer.automatic(layers, start: Look())
    let ours = try Renderer(gpu).deep(layers, look, gradient, margin: 0)
    var stack = MeanStack(width: w, height: h)
    stack.mean = image
    for i in stack.weight.data.indices { stack.weight.data[i] = 1 }
    let core = Developer.develop(StackResult(sky: stack, isFlat: true), look: look, gradient: gradient)
    var sum: Float = 0, bad = 0
    for i in 0..<(w * h) { for c in 0..<3 {
      let d = abs(Float(ours.rgb[i * 3 + c]) / 65535 - core.pixels[i][c])
      sum += d
      if d > 0.06 { bad += 1 }
    } }
    XCTAssertLessThan(sum / Float(w * h * 3), 0.008)
    XCTAssertLessThan(bad, w * h * 3 / 500)
  }

  func testShotSurvivesTheDisk() throws {
    let sky = try HalfImage(gpu, width: 64, height: 48)
    for i in 0..<(64 * 48) { sky.pixels[i] = SIMD4(Float16(i % 97) / 97, 0.5, 0.25, 1) }
    let layers = Layers(width: 64, height: 48, sky: sky, ground: nil, trails: nil, mask: Plane(width: 8, height: 6, fill: 0.5), noise: 0.002)
    var s = Shot(width: 64, height: 48, maskWidth: 8, maskHeight: 6, hasSky: true, noise: 0.002)
    s.up = .right
    s.lens = Lens(horizontalFieldOfView: 100, width: 64, height: 48)
    s.rotation = .identity
    defer { ShotStore.shared.delete(s.id) }
    try ShotStore.shared.save(layers, for: s)
    try ShotStore.shared.save(s)
    XCTAssertEqual(ShotStore.shared.list().first { $0.id == s.id }, s)
    let back = try ShotStore.shared.load(s, gpu)
    XCTAssertEqual(back.sky!.at(13, 7), sky.at(13, 7))
    XCTAssertEqual(back.mask!.data.count, 48)

    // Lying on its side in the memory, upright in the file.
    for f in ExportFormat.allCases {
      let u = try Exporter(gpu: gpu).export(s, layers, as: f)
      defer { try? FileManager.default.removeItem(at: u) }
      XCTAssertGreaterThan(try Data(contentsOf: u).count, 500)
      if f == .tiff {
        let p = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(u as CFURL, nil)!, 0, nil) as! [CFString: Any]
        XCTAssertEqual(p[kCGImagePropertyPixelWidth] as? Int, 48)
        XCTAssertEqual(p[kCGImagePropertyDepth] as? Int, 16)
      }
    }
  }

  func testTurningPutsTheSkyOnTop() {
    // 2 × 1 pixels; the sky is on the right.
    let t = Exporter.turned([1, 1, 1, 9, 9, 9], 2, 1, .right)
    XCTAssertEqual([t.width, t.height], [1, 2])
    XCTAssertEqual(t.rgb, [9, 9, 9, 1, 1, 1])
  }

  @MainActor func testLyingOnTheScreenLooksUp() {
    // World to phone for a phone on its face: out of the screen is down.
    let r = Rotation(x: [0, -1, 0], y: [1, 0, 0], z: [0, 0, 1])
    XCTAssertGreaterThan(r([0, 0, 1]).z, 0.99)
  }

  func testWarmUpFindsTheBadPixels() throws {
    var dice = Dice(s: 21)
    let warm = try WarmUp(gpu, width: w, height: h, scale: SensorScale(), frames: 8)
    for i in 0..<8 {
      let f = try frame(0, time: Double(i), dice: &dice)
      f.data.contents().bindMemory(to: UInt16.self, capacity: w * h)[200 * w + 301] += 90
      try warm.add(f)
    }
    let found = try warm.finish()
    XCTAssertGreaterThan(found.stars.stars.count, 80)
    let bad = found.bad!.contents().bindMemory(to: UInt8.self, capacity: w * h)
    XCTAssertEqual(bad[200 * w + 301], 1)
    XCTAssertLessThan((0..<(w * h)).filter { bad[$0] != 0 }.count, 60)
  }
}
