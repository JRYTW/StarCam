import XCTest
@testable import StarCore

final class PictureTests: XCTestCase {
  func flat(_ v: Float, _ w: Int = 16, _ h: Int = 16) -> RGBImage {
    let p = Plane(width: w, height: h, fill: v)
    return RGBImage(r: p, g: p, b: p)
  }

  func testDemosaicKeepsPlainColoursForEveryPattern() {
    for pattern in BayerPattern.allCases {
      var c = Plane(width: 16, height: 12)
      for y in 0..<12 {
        for x in 0..<16 {
          let red = (x & 1) == pattern.redX && (y & 1) == pattern.redY, blue = (x & 1) != pattern.redX && (y & 1) != pattern.redY
          c[x, y] = red ? 0.3 : blue ? 0.1 : 0.2
        }
      }
      let i = Demosaic.malvar(c, pattern: pattern)
      for k in i.r.data.indices {
        XCTAssertEqual(i.r.data[k], 0.3, accuracy: 0.051 + 0.05)
        XCTAssertEqual(i.g.data[k], 0.2, accuracy: 0.051 + 0.05)
      }
      let s = i.binned(4)
      XCTAssertEqual(s.r[1, 1], 0.3, accuracy: 0.03)
      XCTAssertEqual(s.g[1, 1], 0.2, accuracy: 0.03)
      XCTAssertEqual(s.b[1, 1], 0.1, accuracy: 0.03)
    }
  }

  func testDemosaicOfGreyIsExact() {
    let i = Demosaic.malvar(Plane(width: 16, height: 16, fill: 0.25), pattern: .grbg)
    for k in i.r.data.indices { XCTAssertEqual(i.r.data[k], 0.25, accuracy: 1e-6); XCTAssertEqual(i.b.data[k], 0.25, accuracy: 1e-6) }
  }

  func testHotPixelGoesAndStarStays() {
    var c = Plane(width: 40, height: 40, fill: 0.01)
    c[10, 10] = 0.4
    for (dx, dy, v) in [(0, 0, 0.4), (1, 0, 0.24), (-1, 0, 0.24), (0, 1, 0.24), (0, -1, 0.24)] { c[25 + dx, 25 + dy] = Float(v) }
    Demosaic.removeHotPixels(&c, threshold: 0.05)
    XCTAssertEqual(c[10, 10], 0.01, accuracy: 0.001)
    XCTAssertEqual(c[25, 25], 0.4)
  }

  func testSatelliteIsLeftOutWheneverItComes() {
    let noise = NoiseModel(background: 0.1, sigma: 0.01)
    for bad in [0, 3, 15] {
      var s = MeanStack(width: 16, height: 16)
      for n in 0..<20 { s.add(flat(n == bad ? 0.9 : 0.1 + 0.002 * Float(n % 3)), noise: noise) }
      XCTAssertEqual(s.mean.g[5, 5], 0.102, accuracy: 0.003, "satellite in frame \(bad)")
    }
  }

  func testMeanLowersNoiseByTheRoot() {
    var d = Dice(3)
    var s = MeanStack(width: 40, height: 40)
    for _ in 0..<64 {
      var f = flat(0, 40, 40)
      for i in f.g.data.indices { f.r.data[i] = 0.1 + Float(0.01 * d.normal()); f.g.data[i] = 0.1 + Float(0.01 * d.normal()); f.b.data[i] = 0.1 + Float(0.01 * d.normal()) }
      s.add(f, noise: NoiseModel(background: 0.1, sigma: 0.01))
    }
    let r = Stats.robust(s.mean.g.data)
    XCTAssertEqual(r.median, 0.1, accuracy: 0.0005)
    XCTAssertEqual(r.sigma, 0.00125, accuracy: 0.00025)
  }

  func testLightenKeepsTheBrightest() {
    var s = LightenStack(width: 4, height: 4)
    for v: Float in [0.1, 0.8, 0.2] { s.add(flat(v, 4, 4)) }
    XCTAssertEqual(s.image.g[1, 1], 0.8)
  }

  func testHorizonFromEverySide() {
    // Sky above, ground below, turned into each of the four ways in which the phone can be held.
    for up in [UpDirection.top, .right, .bottom, .left] {
      var d = Dice(5)
      var p = Plane(width: 160, height: 120)
      for y in 0..<120 {
        for x in 0..<160 {
          let height: Double
          switch up {
          case .top: height = 1 - Double(y) / 120
          case .bottom: height = Double(y) / 120
          case .left: height = 1 - Double(x) / 160
          case .right: height = Double(x) / 160
          }
          p[x, y] = (height > 0.25 ? 0.02 : 0.005) + Float(0.002 * d.normal())
        }
      }
      let m = Horizon.detect(p, up: up)
      XCTAssertNotNil(m)
      guard let m else { continue }
      let share = m.data.reduce(0, +) / Float(m.data.count)
      XCTAssertEqual(share, 0.75, accuracy: 0.05, "\(up)")
      let (sx, sy) = [(80, 10), (150, 60), (80, 110), (10, 60)][up.rawValue]
      XCTAssertEqual(m[sx, sy], 1, "\(up)")
    }
  }

  func testTreesAroundAFreeSky() {
    var d = Dice(12)
    var p = Plane(width: 168, height: 126)
    for y in 0..<126 {
      for x in 0..<168 {
        let r = Float((x - 84) * (x - 84) + (y - 63) * (y - 63)) / Float(84 * 84 + 63 * 63)
        p[x, y] = (x < 30 && y > 50 ? 0.004 : 0.02 / (1 + 0.8 * r)) + Float(0.001 * d.normal())
      }
    }
    let m = Horizon.obstructions(p)!
    XCTAssertEqual(m[10, 100], 0)
    XCTAssertEqual(m[84, 63], 1)
    XCTAssertEqual(m[165, 3], 1, "a dark corner is no tree")
    for y in 0..<126 { for x in 0..<30 where y > 50 { p[x, y] = 0.02 } }
    XCTAssertNil(Horizon.obstructions(p))
  }

  func testNoHorizonInAPlainSky() {
    var d = Dice(6)
    var p = Plane(width: 160, height: 120, fill: 0.02)
    for i in p.data.indices { p.data[i] += Float(0.002 * d.normal()) }
    XCTAssertNil(Horizon.detect(p))
  }

  func testGradientFindsLightPollutionAndLeavesTheBand() {
    var img = flat(0, 96, 72)
    for y in 0..<72 {
      for x in 0..<96 {
        let g = 0.02 + 0.0004 * Float(x) + 0.0002 * Float(y), band: Float = abs(x - y) < 7 ? 0.01 : 0
        img.r[x, y] = g * 1.2 + band
        img.g[x, y] = g + band
        img.b[x, y] = g * 0.7 + band
      }
    }
    let f = Gradient.fit(img)
    func rest(_ x: Int, _ y: Int) -> Float { img.g[x, y] - f.value((Float(x) - 47.5) / 48, (Float(y) - 35.5) / 48).y }
    XCTAssertEqual(rest(80, 10), 0, accuracy: 0.002)
    XCTAssertEqual(rest(10, 60), 0, accuracy: 0.002)
    XCTAssertGreaterThan(rest(40, 40), 0.006)
  }

  func testStretchPutsTheSkyWhereItBelongs() {
    var img = flat(0, 64, 64)
    var d = Dice(8)
    for i in img.g.data.indices { let v = 0.01 + Float(0.001 * d.normal()); img.r.data[i] = v; img.g.data[i] = v; img.b.data[i] = v }
    let l = Developer.autoStretch(img, look: Look())
    let v = Developer.stretch(Developer.normalize(SIMD3(repeating: 0.01), l), l)
    XCTAssertEqual(v.y, 0.17, accuracy: 0.02)
    XCTAssertEqual(v.x, v.z, accuracy: 0.001)
  }

  func testWaveletsWithoutAnyWishChangeNothing() {
    var l = Look()
    (l.structure, l.clarity, l.sharpen, l.denoise, l.colorDenoise, l.starReduction) = (0, 0, 0, 0, 0, 0)
    var d = Dice(2)
    let img = (0..<(48 * 40)).map { _ in SIMD3<Float>(Float(d.unit()), Float(d.unit()), Float(d.unit())) }
    let noise = NoiseMap(columns: 1, rows: 1, values: [0.1, 0.1, 0, 0])
    for pass in [Developer.Pass.denoise, .structure] {
    let out = Developer.wavelets(img, width: 48, height: 40, look: l, noise: noise, pass: pass)
    for i in img.indices { XCTAssertEqual(out[i].y, img[i].y, accuracy: 1e-4); XCTAssertEqual(out[i].x, img[i].x, accuracy: 1e-4) }
    }
  }

  func testMeteorIsFoundAndSatelliteIsNot() {
    func frame(_ n: Int) -> Plane {
      var p = draw([], width: 300, height: 200, noise: 0.001, seed: UInt64(n + 50))
      func line(_ x: Double, _ y: Double, _ dx: Double, _ dy: Double, _ len: Int) { for s in 0..<len { p[Int(x + dx * Double(s)), Int(y + dy * Double(s))] += 0.03 } }
      if (3...6).contains(n) { line(20 + 45 * Double(n - 3), 60, 1, 0.1, 45) }
      if n == 5 { line(200, 120, 0.8, 0.6, 50) }
      return p
    }
    let m = MeteorDetector()
    var events: [MeteorDetector.Event] = []
    for n in 0..<10 { events += m.add(frame(n), frame: n) }
    events += m.finish()
    XCTAssertEqual(events.map(\.frame), [5])
  }
}
