import Foundation

/// How the lens draws the sky on the sensor: a pinhole with a little barrel distortion.
public struct Lens: Codable, Equatable {
  /// Focal length in pixels, for a picture of `width` x `height`.
  public var focal: Double
  public var k1: Double
  public var k2: Double
  public var width: Int, height: Int

  public init(focal: Double, k1: Double = 0, k2: Double = 0, width: Int, height: Int) {
    self.focal = focal
    self.k1 = k1
    self.k2 = k2
    self.width = width
    self.height = height
  }

  public init(horizontalFieldOfView degrees: Double, width: Int, height: Int) {
    self.init(focal: Double(width) / 2 / tan(degrees * .pi / 360), width: width, height: height)
  }

  /// Unit vector: x right, y down, z forward.
  @inlinable public func ray(_ x: Double, _ y: Double) -> SIMD3<Double> {
    let u = (x - Double(width - 1) / 2) / focal, v = (y - Double(height - 1) / 2) / focal
    var s = 1.0
    if k1 != 0 || k2 != 0 {
      // Newton for r (1 + k1 r² + k2 r⁴) = d, with r = s d.
      let q = u * u + v * v
      for _ in 0..<6 {
        let p = q * s * s
        s -= (s * (1 + k1 * p + k2 * p * p) - 1) / max(0.1, 1 + 3 * k1 * p + 5 * k2 * p * p)
      }
    }
    let r = SIMD3(u * s, v * s, 1)
    return r / (r.x * r.x + r.y * r.y + 1).squareRoot()
  }

  @inlinable public func pixel(_ r: SIMD3<Double>) -> (x: Double, y: Double)? {
    guard r.z > 0.05 else { return nil }
    let u = r.x / r.z, v = r.y / r.z, q = u * u + v * v
    // Beyond this the polynomial turns back.
    guard 1 + 3 * k1 * q + 5 * k2 * q * q > 0.05, q < 25 else { return nil }
    let s = focal * (1 + k1 * q + k2 * q * q)
    return (u * s + Double(width - 1) / 2, v * s + Double(height - 1) / 2)
  }

  public func scaled(by s: Double) -> Lens {
    Lens(focal: focal * s, k1: k1, k2: k2, width: Int(Double(width) * s), height: Int(Double(height) * s))
  }
}

/// A rotation with its columns, quick to apply.
public struct Rotation: Codable, Equatable {
  public var x: SIMD3<Double>, y: SIMD3<Double>, z: SIMD3<Double>
  public static let identity = Rotation(x: [1, 0, 0], y: [0, 1, 0], z: [0, 0, 1])

  public init(x: SIMD3<Double>, y: SIMD3<Double>, z: SIMD3<Double>) {
    self.x = x
    self.y = y
    self.z = z
  }

  /// Row by row.
  public init(rows m: [Double]) { self.init(x: [m[0], m[3], m[6]], y: [m[1], m[4], m[7]], z: [m[2], m[5], m[8]]) }

  /// About the direction of `w`, by its length.
  public init(vector w: SIMD3<Double>) { self.init(rows: Matrix3.rotation([w.x, w.y, w.z])) }

  @inlinable public func callAsFunction(_ v: SIMD3<Double>) -> SIMD3<Double> { x * v.x + y * v.y + z * v.z }
  /// First `o`, then this one. Made square again each time: over hundreds of frames tiny errors would grow without limit.
  public func after(_ o: Rotation) -> Rotation {
    let a = unit(self(o.x)), b = self(o.y), y = unit(b - a * dot(a, b))
    return Rotation(x: a, y: y, z: cross(a, y))
  }
  public var inverse: Rotation { Rotation(x: [x.x, y.x, z.x], y: [x.y, y.y, z.y], z: [x.z, y.z, z.z]) }

  /// Angle between two rotations in degrees.
  public func distance(to o: Rotation) -> Double {
    let t = dot(x, o.x) + dot(y, o.y) + dot(z, o.z)
    return acos(max(-1, min(1, (t - 1) / 2))) * 180 / .pi
  }

  /// The rotation that best takes each `a` to its `b`.
  static func fit(_ pairs: [(a: SIMD3<Double>, b: SIMD3<Double>)], start: Rotation, scale: Double? = nil) -> Rotation? {
    var r = start
    for _ in 0..<15 {
      var m = [Double](repeating: 0, count: 9), v = [0.0, 0, 0]
      for p in pairs {
        let a = r(p.a), d = p.b - a
        var w = 1.0
        if let scale { w = 1 / (1 + dot(d, d) / (scale * scale)) }
        let c = cross(a, p.b)
        for i in 0..<3 {
          for j in 0..<3 { m[i * 3 + j] += w * ((i == j ? 1 : 0) - a[i] * a[j]) }
          v[i] += w * c[i]
        }
      }
      guard let w = solveLinear(m, v) else { return nil }
      r = Rotation(vector: SIMD3(w[0], w[1], w[2])).after(r)
      if w.map(abs).max()! < 1e-11 { break }
    }
    return r
  }

  /// From two directions each.
  static func triad(_ a1: SIMD3<Double>, _ a2: SIMD3<Double>, _ b1: SIMD3<Double>, _ b2: SIMD3<Double>) -> Rotation {
    func frame(_ u: SIMD3<Double>, _ v: SIMD3<Double>) -> Rotation {
      let n = unit(cross(u, v))
      return Rotation(x: u, y: n, z: cross(u, n))
    }
    return frame(b1, b2).after(frame(a1, a2).inverse)
  }
}

@inlinable func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }
@inlinable func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
  SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}
@inlinable func unit(_ a: SIMD3<Double>) -> SIMD3<Double> { a / dot(a, a).squareRoot() }

/// A picture in linear light that can be read between its pixels.
public protocol LinearImage {
  var width: Int { get }
  var height: Int { get }
  func cubic(_ x: Float, _ y: Float) -> SIMD3<Float>
}

extension RGBImage: LinearImage {
  public func cubic(_ x: Float, _ y: Float) -> SIMD3<Float> {
    let c = Resample.cubic(self, x, y)
    return SIMD3(c.r, c.g, c.b)
  }
}

/// The stack of one lens.
public struct MosaicPanel {
  public var sky: LinearImage
  public var ground: LinearImage?
  /// Share of all frames that each part of the sky has got, from 0 to 1.
  public var coverage: Plane?
  public var mask: Plane?
  /// A small copy, to compare the brightness of the sky.
  public var small: RGBImage
  /// In pixels of `lens`.
  public var stars: [Star]
  public var lens: Lens
  /// Camera to world as the sensors say. The compass may be wrong by several degrees.
  public var attitude: Rotation
  /// Seconds since the first panel.
  public var time: Double
  /// How much this lens is worth where two overlap: light per pixel and second, for example.
  public var quality: Float

  public init(sky: LinearImage, ground: LinearImage? = nil, coverage: Plane? = nil, mask: Plane? = nil, small: RGBImage, stars: [Star], lens: Lens, attitude: Rotation, time: Double, quality: Float = 1) {
    self.sky = sky
    self.ground = ground
    self.coverage = coverage
    self.mask = mask
    self.small = small
    self.stars = stars
    self.lens = lens
    self.attitude = attitude
    self.time = time
    self.quality = quality
  }
}

/// Joins the stacks of several lenses into one sky, by the stars that they share.
public enum Mosaic {
  static let earth = 7.2921e-5

  public struct Solution {
    public var lenses: [Lens]
    /// Camera to the sky as it stood over the place at the time of the first panel.
    public var rotations: [Rotation]
    /// Panels that hang together by stars. The others are not used.
    public var joined: [Bool]
    /// Typical distance of the same star in two panels, in pixels of the wider lens.
    public var error: Double
    /// Turns brightness of the panel into that of the first one.
    public var gains: [Float]

    public init(lenses: [Lens], rotations: [Rotation], joined: [Bool], error: Double, gains: [Float]) {
      self.lenses = lenses
      self.rotations = rotations
      self.joined = joined
      self.error = error
      self.gains = gains
    }
  }

  /// The turn of the sky over a place in `seconds`, in world axes (x north, y west, z up).
  static func skyTurn(latitude: Double, seconds: Double) -> Rotation {
    let a = latitude * .pi / 180
    return Rotation(vector: SIMD3(cos(a), 0, sin(a)) * (-earth * seconds))
  }

  public static func solve(_ panels: [(stars: [Star], lens: Lens, attitude: Rotation, time: Double)], latitude: Double?) -> Solution {
    let n = panels.count
    var lenses = panels.map(\.lens)
    // What the camera sees now stood elsewhere at the beginning.
    let guess = panels.map { p in latitude.map { skyTurn(latitude: $0, seconds: p.time).inverse.after(p.attitude) } ?? p.attitude }
    var views = panels.indices.map { LensFit.View(rotation: guess[$0], fixed: $0 == 0, lens: $0) }
    var joined = [Bool](repeating: false, count: n)
    guard n > 0 else { return Solution(lenses: [], rotations: [], joined: [], error: 0, gains: []) }
    joined[0] = true
    // The brightest stars of the smaller field are among many more of the larger one.
    let lists = panels.map { Array($0.stars.sorted { $0.flux > $1.flux }.prefix(400)) }
    var rays = panels.indices.map { i in lists[i].map { lenses[i].ray($0.x, $0.y) } }

    var changed = true
    while changed {
      changed = false
      for i in 0..<n where joined[i] {
        for j in 0..<n where !joined[j] {
          let between = views[i].rotation.inverse.after(guess[j])
          guard let (r, hits) = register(rays[j], rays[i], guess: between, tolerance: 0.006), hits >= 8 else { continue }
          views[j].rotation = views[i].rotation.after(r)
          joined[j] = true
          changed = true
        }
      }
    }

    var error = 0.0
    var gains = [Float](repeating: 1, count: n)
    for tolerance in [0.006, 0.003, 0.002, 0.0015] {
      var shared: [LensFit.Pair] = []
      for i in 0..<n where joined[i] {
        for j in (i + 1)..<max(n, i + 1) where joined[j] {
          var ratio: [Float] = []
          for (k, l) in nearest(rays[i], rays[j], by: views[j].rotation.inverse.after(views[i].rotation), tolerance) {
            let a = lists[i][k], b = lists[j][l]
            shared.append(.init(a: i, ax: a.x, ay: a.y, b: j, bx: b.x, by: b.y))
            // The light of a star does not depend on the focal length, that of the sky per pixel does.
            ratio.append(a.flux / b.flux)
          }
          if i == 0, ratio.count >= 5 { gains[j] = Stats.median(ratio) * Float(pow(lenses[j].focal / lenses[i].focal, 2)) }
        }
      }
      guard shared.count >= 8 else { break }
      var part = views
      for i in 0..<n where !joined[i] { part[i].fixed = true }
      guard LensFit.solve(&part, &lenses, shared, told: panels.map(\.lens), rounds: 5) else { break }
      views = part
      rays = panels.indices.map { i in lists[i].map { lenses[i].ray($0.x, $0.y) } }
      error = Double(Stats.median(LensFit.lengths(LensFit.residuals(views, lenses, shared)).map { Float($0) }))
    }
    return Solution(lenses: lenses, rotations: views.map(\.rotation), joined: joined, error: error, gains: gains)
  }

  /// Pairs (index in `a`, index in `b`) of stars that lie on each other after `r` has turned `a`.
  static func nearest(_ a: [SIMD3<Double>], _ b: [SIMD3<Double>], by r: Rotation, _ tolerance: Double) -> [(Int, Int)] {
    var out: [(Int, Int)] = [], used = Set<Int>()
    for (k, v) in a.enumerated() {
      let t = r(v)
      var best = tolerance * tolerance, at = -1
      for (l, w) in b.enumerated() {
        let d = w - t, e = dot(d, d)
        if e < best {
          best = e
          at = l
        }
      }
      if at >= 0, used.insert(at).inserted { out.append((k, at)) }
    }
    return out
  }

  /// Turns `from` onto `to`. Triangles on the sphere keep the lengths of their sides however the camera is held.
  static func register(_ from: [SIMD3<Double>], _ to: [SIMD3<Double>], guess: Rotation, tolerance: Double) -> (Rotation, Int)? {
    // Only stars that can be in both pictures.
    let slack = 0.3
    let limits = to.reduce(into: (1.0, 0.0)) { $0.0 = min($0.0, $1.z); $0.1 = max($0.1, $1.z) }
    let a = Array(from.filter { guess($0).z > limits.0 - slack }.prefix(90)), back = guess.inverse
    let low = from.map(\.z).min() ?? 0
    let b = Array(to.filter { back($0).z > low - slack }.prefix(90))
    guard a.count >= 6, b.count >= 6 else { return nil }
    typealias Triangle = (s: SIMD3<Double>, i: Int, j: Int, k: Int)
    func triangles(_ v: [SIMD3<Double>]) -> [Triangle] {
      var out: [Triangle] = [], seen = Set<Int>()
      for i in v.indices {
        let near = v.indices.filter { $0 != i }.sorted { dot(v[$0], v[i]) > dot(v[$1], v[i]) }.prefix(9)
        for (n, j) in near.enumerated() {
          for k in near.dropFirst(n + 1) {
            let key = [i, j, k].sorted()
            guard seen.insert(key[0] * 1_000_000 + key[1] * 1000 + key[2]).inserted else { continue }
            func side(_ p: Int, _ q: Int) -> Double { let d = v[p] - v[q]; return dot(d, d).squareRoot() }
            let s = [(side(j, k), i), (side(i, k), j), (side(i, j), k)].sorted { $0.0 > $1.0 }
            guard s[2].0 > 0.02, s[0].0 - s[1].0 > 0.004, s[1].0 - s[2].0 > 0.004 else { continue }
            out.append((SIMD3(s[0].0, s[1].0, s[2].0), s[0].1, s[1].1, s[2].1))
          }
        }
      }
      return out.sorted { $0.s.x < $1.s.x }
    }
    let ta = triangles(a), tb = triangles(b)
    var best: (Rotation, Int)?
    var checked = 0, first = 0
    for t in ta {
      // Uncorrected distortion changes a length by up to a few percent.
      let e = 0.0025 + 0.012 * t.s.x
      while first < tb.count, tb[first].s.x < t.s.x - 0.0025 - 0.03 * t.s.x { first += 1 }
      var q = first
      while q < tb.count, tb[q].s.x <= t.s.x + e {
        let u = tb[q]
        q += 1
        guard abs(u.s.x - t.s.x) <= e, abs(u.s.y - t.s.y) <= e, abs(u.s.z - t.s.z) <= e else { continue }
        let r = Rotation.triad(a[t.j], a[t.k], b[u.j], b[u.k])
        let third = r(a[t.i]) - b[u.i]
        // A compass is seldom wrong by more than this.
        guard dot(third, third) < 4 * tolerance * tolerance, r.distance(to: guess) < 25 else { continue }
        checked += 1
        if checked > 6000 { break }
        let hits = nearest(a, b, by: r, tolerance).count
        if hits > (best?.1 ?? 0) { best = (r, hits) }
      }
    }
    guard var found = best, found.1 >= 6 else { return nil }
    for _ in 0..<4 {
      let p = nearest(from, to, by: found.0, tolerance)
      guard p.count >= 6, let r = Rotation.fit(p.map { (from[$0.0], to[$0.1]) }, start: found.0, scale: tolerance / 2) else { return nil }
      found = (r, p.count)
    }
    return found
  }

  // MARK: Picture

  public enum Projection: String, Codable, CaseIterable {
    /// As the first lens draws it.
    case camera
    /// The zenith in the middle and the horizon around it, north at the top: like a star chart.
    case fisheye
  }

  public struct Row {
    /// Red, green, blue and weight in turn.
    public var sky: [Float], ground: [Float]
    public var mask: [Float]
  }

  /// How far from the zenith the picture of the lens reaches, in degrees.
  static func reach(_ lens: Lens, _ rotation: Rotation) -> Double {
    let w = Double(lens.width - 1), h = Double(lens.height - 1)
    let lowest = [(0, 0), (w, 0), (0, h), (w, h), (w / 2, 0), (w / 2, h), (0, h / 2), (w, h / 2)].map { rotation(lens.ray($0.0, $0.1)).z }.min()!
    return min(90, acos(max(-1, min(1, lowest))) * 180 / .pi + 1)
  }

  public static func size(_ projection: Projection, _ lens: Lens, _ rotation: Rotation) -> (width: Int, height: Int) {
    let side = min(4096, Int(lens.focal * reach(lens, rotation) * .pi / 90))
    return projection == .camera ? (lens.width, lens.height) : (side, side)
  }

  /// Hands out the rows of the joined picture, from several threads at once.
  public static func render(_ panels: [MosaicPanel], _ solution: Solution, projection: Projection, latitude: Double?, vignette: Float = 0,
                            row write: @escaping (Int, Row) -> Void) {
    let use = panels.indices.filter { solution.joined[$0] }
    guard let first = use.first else { return }
    let (w, h) = size(projection, solution.lenses[first], solution.rotations[first])
    let sky = solution.rotations
    // Trees and roofs do not turn with the sky.
    let ground = panels.indices.map { i in latitude.map { skyTurn(latitude: $0, seconds: panels[i].time - panels[first].time).after(sky[i]) } ?? sky[i] }
    let toSky = sky.map(\.inverse), toGround = ground.map(\.inverse)
    let levels = balance(panels, use, solution, vignette), far = reach(solution.lenses[first], sky[first])

    func direction(_ x: Int, _ y: Int) -> SIMD3<Double>? {
      if projection == .camera { return sky[first](solution.lenses[first].ray(Double(x), Double(y))) }
      let dx = Double(x) + 0.5 - Double(w) / 2, dy = Double(y) + 0.5 - Double(h) / 2
      let r = (dx * dx + dy * dy).squareRoot() / Double(w) * 2 * far
      guard r < far else { return nil }
      // East is at the left, as seen by somebody who looks up.
      let az = atan2(-dx, -dy), alt = (90 - r) * .pi / 180
      return SIMD3(cos(alt) * cos(az), -cos(alt) * sin(az), sin(alt))
    }

    /// Colour, weight and share of sky of one panel in one direction.
    func sample(_ i: Int, _ image: LinearImage, _ r: SIMD3<Double>) -> (SIMD3<Float>, Float, Float)? {
      let lens = solution.lenses[i]
      guard let p = lens.pixel(r) else { return nil }
      let edge = min(min(p.x, Double(lens.width - 1) - p.x), min(p.y, Double(lens.height - 1) - p.y))
      guard edge >= (i == first ? -0.01 : 2) else { return nil }
      let q = Double(image.width) / Double(lens.width)
      let c = image.cubic(Float((p.x + 0.5) * q - 0.5), Float((p.y + 0.5) * q - 0.5))
      let share = panels[i].mask.map { Resample.mask($0, Float(p.x), Float(p.y), lens.width, lens.height) } ?? 1
      let t = Float(min(1, edge / (Double(min(lens.width, lens.height)) * 0.2)))
      let covered = panels[i].coverage.map { Resample.mask($0, Float(p.x), Float(p.y), lens.width, lens.height) } ?? 1
      // A place that only a few frames have seen is all noise.
      guard covered > 0.25 else { return nil }
      // The first lens carries the picture; only it may go to the very edge.
      let fade = i == first ? 0.02 + t : t * t * (3 - 2 * t)
      return (c * (solution.gains[i] * flat(lens, p.x, p.y, vignette)), fade * covered * panels[i].quality, share)
    }

    DispatchQueue.concurrentPerform(iterations: h) { y in
      var out = Row(sky: [Float](repeating: 0, count: w * 4), ground: [Float](repeating: 0, count: w * 4), mask: [Float](repeating: 0, count: w))
      func put(_ row: inout [Float], _ x: Int, _ sum: SIMD3<Float>, _ weight: Float) {
        guard weight > 0 else { return }
        row[x * 4] = sum.x / weight
        row[x * 4 + 1] = sum.y / weight
        row[x * 4 + 2] = sum.z / weight
        row[x * 4 + 3] = 1
      }
      for x in 0..<w {
        guard let d = direction(x, y) else { continue }
        var s = SIMD3<Float>.zero, ws: Float = 0, g = SIMD3<Float>.zero, wg: Float = 0, share: Float = 0
        for i in use {
          if let (c, e, isSky) = sample(i, panels[i].sky, toSky[i](d)), e * isSky > 1e-7 {
            s += (c + levels[i]) * (e * isSky)
            ws += e * isSky
          }
          if let picture = panels[i].ground, let (c, e, isSky) = sample(i, picture, toGround[i](d)) {
            g += (c + levels[i] * isSky) * e
            wg += e
            share += isSky * e
          }
        }
        put(&out.sky, x, s, ws)
        put(&out.ground, x, g, wg)
        out.mask[x] = wg > 0 ? share / wg : (ws > 0 ? 1 : 0)
      }
      write(y, out)
    }
  }

  /// The joined picture as a stack like any other. The app writes the rows into its own memory instead.
  public static func picture(_ panels: [MosaicPanel], _ s: Solution, projection: Projection, latitude: Double?, vignette: Float = 0) -> StackResult {
    guard let first = s.joined.firstIndex(of: true) else { return StackResult() }
    let (w, h) = size(projection, s.lenses[first], s.rotations[first])
    var sky = MeanStack(width: w, height: h), ground = sky, mask = Plane(width: w, height: h)
    let lock = NSLock()
    render(panels, s, projection: projection, latitude: latitude, vignette: vignette) { y, row in
      lock.lock()
      defer { lock.unlock() }
      for x in 0..<w {
        let i = y * w + x
        (sky.mean.r.data[i], sky.mean.g.data[i], sky.mean.b.data[i], sky.weight.data[i]) = (row.sky[x * 4], row.sky[x * 4 + 1], row.sky[x * 4 + 2], row.sky[x * 4 + 3])
        (ground.mean.r.data[i], ground.mean.g.data[i], ground.mean.b.data[i], ground.weight.data[i]) = (row.ground[x * 4], row.ground[x * 4 + 1], row.ground[x * 4 + 2], row.ground[x * 4 + 3])
        mask.data[i] = row.mask[x]
      }
    }
    let hasGround = panels.contains { $0.ground != nil }
    return StackResult(sky: sky, ground: hasGround ? ground : nil, mask: hasGround ? mask : nil, isFlat: true)
  }

  /// Lenses let less light into the corners.
  @inlinable static func flat(_ lens: Lens, _ x: Double, _ y: Double, _ vignette: Float) -> Float {
    let dx = x - Double(lens.width - 1) / 2, dy = y - Double(lens.height - 1) / 2
    return 1 + vignette * Float((dx * dx + dy * dy) / (Double(lens.width * lens.width + lens.height * lens.height) / 4))
  }

  /// What has to be added to each further panel so that it agrees with the first where they overlap.
  static func balance(_ panels: [MosaicPanel], _ use: [Int], _ s: Solution, _ vignette: Float) -> [SIMD3<Float>] {
    var out = [SIMD3<Float>](repeating: .zero, count: panels.count)
    guard let first = use.first else { return out }
    func value(_ i: Int, _ x: Double, _ y: Double) -> SIMD3<Float>? {
      let l = s.lenses[i], p = panels[i].small
      guard x > 8, y > 8, x < Double(l.width - 9), y < Double(l.height - 9) else { return nil }
      if let m = panels[i].mask, Resample.mask(m, Float(x), Float(y), l.width, l.height) < 0.98 { return nil }
      func one(_ c: Plane) -> Float { Resample.mask(c, Float(x), Float(y), l.width, l.height) }
      return SIMD3(one(p.r), one(p.g), one(p.b)) * (flat(l, x, y, vignette) * s.gains[i])
    }
    for i in use.dropFirst() {
      let l = s.lenses[i], r = s.rotations[first].inverse.after(s.rotations[i])
      var d: [SIMD3<Float>] = []
      for gy in 1..<48 {
        for gx in 1..<64 {
          let x = Double(gx * l.width) / 64, y = Double(gy * l.height) / 48
          guard let t = s.lenses[first].pixel(r(l.ray(x, y))), let a = value(i, x, y), let b = value(first, t.x, t.y) else { continue }
          d.append(b - a)
        }
      }
      guard d.count > 15 else { continue }
      for c in 0..<3 { out[i][c] = Stats.median(d.map { $0[c] }) }
    }
    return out
  }
}
