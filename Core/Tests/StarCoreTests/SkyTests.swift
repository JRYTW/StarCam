import XCTest
@testable import StarCore

struct Dice: RandomNumberGenerator {
  var s: UInt64
  init(_ v: UInt64) { s = v &* 0x9E3779B97F4A7C15 | 1 }
  mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s &* 0x2545F4914F6CDD1D }
  mutating func unit() -> Double { Double.random(in: 0..<1, using: &self) }
  mutating func normal() -> Double { (-2 * log(max(unit(), 1e-300))).squareRoot() * cos(2 * .pi * unit()) }
}

func draw(_ stars: [Star], width: Int, height: Int, sigma: Double = 1, sky: Float = 0.01, noise: Double = 0.001, seed: UInt64 = 1) -> Plane {
  var d = Dice(seed)
  var p = Plane(width: width, height: height, fill: sky)
  for i in p.data.indices { p.data[i] += Float(noise * d.normal()) }
  for s in stars {
    for y in max(0, Int(s.y) - 6)...min(height - 1, Int(s.y) + 7) where s.y > -6 && s.y < Double(height) + 5 {
      for x in max(0, Int(s.x) - 6)...max(max(0, Int(s.x) - 6), min(width - 1, Int(s.x) + 7)) {
        let r = pow(Double(x) - s.x, 2) + pow(Double(y) - s.y, 2)
        p[x, y] += s.flux * Float(exp(-r / (2 * sigma * sigma)) / (2 * .pi * sigma * sigma))
      }
    }
  }
  return p
}

func randomStars(_ n: Int, width: Int, height: Int, seed: UInt64) -> [Star] {
  var d = Dice(seed)
  return (0..<n).map { _ in
    Star(x: 12 + d.unit() * Double(width - 24), y: 12 + d.unit() * Double(height - 24), flux: Float(0.04 * pow(d.unit() + 0.01, -0.8)))
  }
}

final class SkyTests: XCTestCase {
  func testFindsStarsAtTheRightPlace() {
    let real = randomStars(80, width: 400, height: 300, seed: 3)
    let field = StarDetector().detect(in: draw(real, width: 400, height: 300))
    XCTAssertGreaterThan(field.stars.count, 65)
    let errors = field.stars.compactMap { s in real.map { hypot($0.x - s.x, $0.y - s.y) }.min() }
    let bright = field.stars.prefix(field.stars.count / 2).compactMap { s in real.map { hypot($0.x - s.x, $0.y - s.y) }.min() }
    XCTAssertLessThan(Stats.median(bright.map { Float($0) }), 0.1)
    XCTAssertLessThan(Stats.median(errors.map { Float($0) }), 0.12)
    XCTAssertEqual(field.background, 0.01, accuracy: 0.001)
    XCTAssertLessThan(errors.filter { $0 > 2 }.count, 3, "false stars")
  }

  func testEmptyNoiseHasNoStars() {
    let field = StarDetector().detect(in: draw([], width: 600, height: 400, seed: 9))
    XCTAssertLessThan(field.stars.count, 4)
  }

  func testBlurredStarsHaveALargerRadius() {
    let s = randomStars(40, width: 400, height: 300, seed: 5)
    let sharp = StarDetector().detect(in: draw(s, width: 400, height: 300, sigma: 0.8)).medianHFR!
    let soft = StarDetector().detect(in: draw(s, width: 400, height: 300, sigma: 1.8)).medianHFR!
    XCTAssertGreaterThan(soft, sharp * 1.4)
  }

  // MARK: Alignment

  let lens = Lens(focal: 760, k1: -0.045, k2: 0.004, width: 2016, height: 1512)
  let told = Lens(focal: 752, width: 2016, height: 1512)
  let axis = SIMD3(0.3, -0.6, 0.74) / 0.9987

  func moved(_ s: [Star], _ r: Rotation, _ lens: Lens, noise: Double = 0, seed: UInt64 = 1) -> [Star] {
    var d = Dice(seed)
    return s.compactMap { q in
      guard let p = lens.pixel(r(lens.ray(q.x, q.y))), p.x > 0, p.y > 0, p.x < Double(lens.width), p.y < Double(lens.height) else { return nil }
      return Star(x: p.x + noise * d.normal(), y: p.y + noise * d.normal(), flux: q.flux, hfr: 1)
    }
  }

  /// Twenty minutes with an ultra-wide lens whose distortion nobody has told.
  func testFollowsTheSkyAndLearnsTheLens() {
    let stars = randomStars(260, width: 2016, height: 1512, seed: 7)
    let a = Aligner(lens: told)
    XCTAssertEqual(a.align(StarField(stars: stars), time: 0).verdict, .reference)
    var errors: [Float] = []
    for n in 1...240 {
      let t = Double(n) * 5, r = Rotation(vector: axis * (Mosaic.earth * t))
      let got = a.align(StarField(stars: moved(stars, r, lens, noise: 0.1, seed: UInt64(n))), time: t)
      XCTAssertEqual(got.verdict, .accepted, "frame \(n)")
      for (x, y) in [(200.0, 200.0), (1800, 300), (1000, 1300)] {
        let p = got.warp.apply(x, y)!, q = lens.pixel(r(lens.ray(x, y)))!
        errors.append(Float(hypot(p.x - q.x, p.y - q.y)))
      }
    }
    XCTAssertLessThan(Stats.median(errors), 0.15)
    XCTAssertLessThan(errors.max()!, 0.6)
    XCTAssertEqual(a.lens.k1, lens.k1, accuracy: 0.015)
    XCTAssertEqual(a.lens.focal, lens.focal, accuracy: 6)
  }

  func testFindsTheSkyAgainAfterAPush() {
    let stars = randomStars(160, width: 2016, height: 1512, seed: 8)
    let a = Aligner(lens: lens)
    _ = a.align(StarField(stars: stars), time: 0)
    let r = Rotation(vector: SIMD3(0.03, -0.05, 0.12))
    let got = a.align(StarField(stars: moved(stars, r, lens)), time: 1)
    XCTAssertEqual(got.verdict, .accepted)
    XCTAssertLessThan(got.warp.rotation.distance(to: r), 0.01)
  }

  func testRefusesADifferentSky() {
    let a = Aligner(lens: lens)
    _ = a.align(StarField(stars: randomStars(120, width: 2016, height: 1512, seed: 8)), time: 0)
    XCTAssertFalse(a.align(StarField(stars: randomStars(120, width: 2016, height: 1512, seed: 99)), time: 1).verdict.isGood)
  }

  func testRotationStaysARotation() {
    var r = Rotation(vector: SIMD3(0.1, 0.2, 0.3))
    let s = Rotation(vector: SIMD3(1e-3, 2e-3, -1e-3))
    for _ in 0..<20000 { r = s.after(r) }
    XCTAssertEqual(dot(r.x, r.x), 1, accuracy: 1e-12)
    XCTAssertEqual(dot(r.x, r.y), 0, accuracy: 1e-12)
    XCTAssertEqual(r.after(r.inverse).distance(to: .identity), 0, accuracy: 1e-5)
  }

  func testGridAgreesWithTheWarp() {
    let w = SkyWarp(lens: lens, rotation: Rotation(vector: SIMD3(0.02, 0.01, -0.03))), g = WarpGrid(w)
    for (x, y) in [(17, 40), (1000, 777), (1990, 1490)] {
      let p = w.apply(Double(x), Double(y))!, q = g.at(x, y)
      XCTAssertEqual(Double(q.x), p.x, accuracy: 0.02)
      XCTAssertEqual(Double(q.y), p.y, accuracy: 0.02)
    }
  }

  func testScaledWarpAgrees() {
    let w = SkyWarp(lens: lens, rotation: Rotation(vector: SIMD3(0.02, 0.01, -0.03)))
    // Pixel (x, y) of the small picture covers the pixels 2x and 2x + 1 of the large one.
    let p = w.apply(100, 200)!, q = w.scaled(by: 2).apply(200.5, 400.5)!
    XCTAssertEqual(q.x, p.x * 2 + 0.5, accuracy: 1e-6)
    XCTAssertEqual(q.y, p.y * 2 + 0.5, accuracy: 1e-6)
  }

  // MARK: Two lenses

  /// Straight up, x of the picture to the north.
  let up = Rotation(x: [1, 0, 0], y: [0, 1, 0], z: [0, 0, 1])

  func testJoinsTheMainLensToTheUltraWideOne() {
    var d = Dice(21)
    let wide = Lens(focal: 1510, k1: -0.045, width: 4032, height: 3024), near = Lens(focal: 2790, k1: -0.02, width: 4032, height: 3024)
    let later = 360.0, turn = Mosaic.skyTurn(latitude: 24, seconds: later)
    var a: [Star] = [], b: [Star] = []
    for _ in 0..<2600 {
      let z = d.unit(), t = d.unit() * 2 * .pi, r = (1 - z * z).squareRoot(), v = SIMD3(r * cos(t), r * sin(t), z)
      let f = Float(pow(d.unit() + 0.001, -0.9))
      if let p = wide.pixel(up.inverse(v)), p.x > 5, p.y > 5, p.x < 4027, p.y < 3019 { a.append(Star(x: p.x + 0.3 * d.normal(), y: p.y + 0.3 * d.normal(), flux: f * 0.05)) }
      if let p = near.pixel(up.inverse(turn(v))), p.x > 5, p.y > 5, p.x < 4027, p.y < 3019 { b.append(Star(x: p.x + 0.3 * d.normal(), y: p.y + 0.3 * d.normal(), flux: f)) }
    }
    let compass = Rotation(vector: SIMD3(0.02, -0.03, 0.15)).after(up)
    let s = Mosaic.solve([(a, Lens(focal: 1520, width: 4032, height: 3024), compass, 0), (b, Lens(focal: 2800, width: 4032, height: 3024), compass, later)], latitude: 24)
    XCTAssertEqual(s.joined, [true, true])
    XCTAssertLessThan(s.error, 0.8)
    // The same direction in both.
    for v in [SIMD3(0.1, 0.05, 1), SIMD3(-0.4, 0.3, 1), SIMD3(0.5, -0.35, 1)].map({ unit($0) }) {
      let p = wide.pixel(v)!, q = near.pixel(turn(v))!
      let world = s.rotations[0](s.lenses[0].ray(p.x, p.y)), back = s.lenses[1].pixel(s.rotations[1].inverse(world))!
      XCTAssertLessThan(hypot(back.x - q.x, back.y - q.y), 3)
    }
    XCTAssertEqual(s.gains[1], Float(0.05 * pow(2790.0 / 1510, 2)), accuracy: 0.01)
  }

  func testJoinedPictureHasNoSeam() {
    let wide = Lens(focal: 100, width: 240, height: 180), near = Lens(focal: 190, width: 240, height: 180)
    func light(_ v: SIMD3<Double>) -> Float { Float(0.1 + 0.05 * v.x + 0.03 * v.y * v.y) }
    let panels = [wide, near].enumerated().map { k, l -> MosaicPanel in
      var img = RGBImage(width: 240, height: 180)
      for y in 0..<180 { for x in 0..<240 { let v = light(up(l.ray(Double(x), Double(y)))) + (k == 1 ? 0.02 : 0); img.r[x, y] = v; img.g[x, y] = v; img.b[x, y] = v } }
      return MosaicPanel(sky: img, small: img.binned(4), stars: [], lens: l, attitude: up, time: 0, quality: k == 1 ? 8 : 1)
    }
    let s = Mosaic.Solution(lenses: [wide, near], rotations: [up, up], joined: [true, true], error: 0, gains: [1, 1])
    let sky = Mosaic.picture(panels, s, projection: .camera, latitude: nil).sky!
    XCTAssertEqual(sky.mean.width, 240)
    for y in 0..<180 { for x in 0..<240 { XCTAssertEqual(sky.mean.g[x, y], light(up(wide.ray(Double(x), Double(y)))), accuracy: 0.002) } }
    let chart = Mosaic.picture(panels, s, projection: .fisheye, latitude: 23.5).sky!
    XCTAssertEqual(chart.mean.width, chart.mean.height)
    XCTAssertEqual(chart.weight[1, 1], 0)
    XCTAssertEqual(chart.mean.g[chart.mean.width / 2, chart.mean.height / 2], 0.1, accuracy: 0.005)
  }

  func testLensGoesBothWays() {
    let l = Lens(focal: 1400, k1: -0.04, width: 2016, height: 1512)
    for (x, y) in [(3.0, 5.0), (1000, 700), (2010, 1500)] {
      let p = l.pixel(l.ray(x, y))!
      XCTAssertEqual(p.x, x, accuracy: 0.01)
      XCTAssertEqual(p.y, y, accuracy: 0.01)
    }
  }
}
