import Foundation

public enum FrameVerdict: String, Equatable {
  case reference, accepted, tooFewStars, notAligned, blurred, cloudy
  public var isGood: Bool { self == .reference || self == .accepted }
}

/// Where a pixel of the reference is in another frame, after the sky has turned by `rotation` over the camera.
public struct SkyWarp: Equatable {
  public var lens: Lens
  public var rotation: Rotation

  public init(lens: Lens, rotation: Rotation = .identity) {
    self.lens = lens
    self.rotation = rotation
  }

  public func apply(_ x: Double, _ y: Double) -> (x: Double, y: Double)? { lens.pixel(rotation(lens.ray(x, y))) }

  /// The same for a picture `s` times as large.
  public func scaled(by s: Double) -> SkyWarp { SkyWarp(lens: lens.scaled(by: s), rotation: rotation) }

  public var largestShift: Double {
    let w = Double(lens.width - 1), h = Double(lens.height - 1)
    return [(0, 0), (w, 0), (0, h), (w, h), (w / 2, h / 2)].compactMap { p in apply(p.0, p.1).map { hypot($0.x - p.0, $0.y - p.1) } }.max() ?? 0
  }
}

/// A warp worked out at every 32nd pixel. In between a straight line is exact to a thousandth of a pixel.
public struct WarpGrid {
  public static let step = 32
  public let columns: Int, rows: Int
  /// x and y in turn. Far outside: this place of the sky is not in the frame.
  public var nodes: [Float]

  public init(_ warp: SkyWarp) {
    columns = warp.lens.width / Self.step + 2
    rows = warp.lens.height / Self.step + 2
    nodes = []
    nodes.reserveCapacity(columns * rows * 2)
    for r in 0..<rows {
      for c in 0..<columns {
        let p = warp.apply(Double(c * Self.step), Double(r * Self.step)) ?? (-1e6, -1e6)
        nodes.append(Float(p.x))
        nodes.append(Float(p.y))
      }
    }
  }

  @inlinable public func at(_ x: Int, _ y: Int) -> (x: Float, y: Float) {
    let c = x / Self.step, r = y / Self.step
    let u = Float(x - c * Self.step) / Float(Self.step), v = Float(y - r * Self.step) / Float(Self.step)
    let i = (r * columns + c) * 2, j = i + columns * 2
    func mix(_ k: Int) -> Float {
      (nodes[i + k] * (1 - u) + nodes[i + 2 + k] * u) * (1 - v) + (nodes[j + k] * (1 - u) + nodes[j + 2 + k] * u) * v
    }
    return (mix(0), mix(1))
  }
}

public struct Alignment {
  public var verdict: FrameVerdict
  public var warp: SkyWarp
  public var matched: Int
  /// Typical distance between matched stars after the alignment, in pixels.
  public var error: Double
}

/// Finds out how the sky has turned since the first frame, and learns the distortion of the lens on the way.
///
/// From one frame to the next the stars move by a fraction of a pixel, so the nearest star to the predicted place is the right
/// one. Only after the phone has been touched are the patterns of the stars compared.
public final class Aligner {
  public private(set) var lens: Lens
  private let told: Lens
  public private(set) var reference: StarField?
  public private(set) var failures = 0
  private var last = Rotation.identity
  private var step = Rotation.identity
  private var typicalCount = 0.0
  private var bestHFR: Float = .infinity
  /// Frames from different times, for the distortion: only a star that has moved far tells about it.
  private var keyframes: [(time: Double, rotation: Rotation, pairs: [(ref: Int, x: Double, y: Double)])] = []
  private var lastKeyShift = 0.0
  private var startTime = 0.0

  /// `lens` describes the picture in which the stars are searched, `told` what the maker says about it if more is known by now.
  public init(lens: Lens, told: Lens? = nil) {
    self.lens = lens
    self.told = told ?? lens
  }

  /// `time` in seconds; only differences count.
  public func align(_ field: StarField, time: Double) -> Alignment {
    guard let reference else {
      guard field.stars.count >= 6 else { return result(.tooFewStars) }
      self.reference = field
      startTime = time
      typicalCount = Double(field.stars.count)
      bestHFR = field.medianHFR ?? .infinity
      return Alignment(verdict: .reference, warp: SkyWarp(lens: lens), matched: field.stars.count, error: 0)
    }
    guard field.stars.count >= 5 else {
      failures += 1
      return result(typicalCount > 15 ? .cloudy : .tooFewStars)
    }
    var fit = refine(reference.stars, field.stars, start: step.after(last))
    if fit == nil { fit = refine(reference.stars, field.stars, start: last) }
    if fit == nil, let (guess, _) = Mosaic.register(rays(reference.stars), rays(field.stars), guess: last, tolerance: 0.004) {
      fit = refine(reference.stars, field.stars, start: guess, radii: [6, 3, 1.5])
    }
    guard let fit else {
      failures += 1
      return result(Double(field.stars.count) < typicalCount * 0.35 ? .cloudy : .notAligned)
    }
    failures = 0
    let move = fit.rotation.after(last.inverse)
    // A push is not a movement that goes on.
    step = SkyWarp(lens: lens, rotation: move).largestShift < 6 ? move : .identity
    last = fit.rotation
    learn(fit, field, time - startTime)

    var verdict = FrameVerdict.accepted
    if let hfr = field.medianHFR {
      if hfr > bestHFR * 1.6 { verdict = .blurred }
      bestHFR = min(bestHFR, hfr)
    }
    if Double(field.stars.count) < typicalCount * 0.4 { verdict = .cloudy }
    if verdict == .accepted { typicalCount += (Double(field.stars.count) - typicalCount) * 0.05 }
    return Alignment(verdict: verdict, warp: SkyWarp(lens: lens, rotation: last), matched: fit.pairs.count, error: fit.error)
  }

  private func result(_ v: FrameVerdict) -> Alignment { Alignment(verdict: v, warp: SkyWarp(lens: lens, rotation: last), matched: 0, error: 0) }
  private func rays(_ s: [Star]) -> [SIMD3<Double>] { s.map { lens.ray($0.x, $0.y) } }

  private struct Fit { var rotation: Rotation, pairs: [(Int, Int)], error: Double }

  /// Nearest neighbours within a shrinking radius, and a new fit each time.
  private func refine(_ ref: [Star], _ frame: [Star], start: Rotation, radii: [Double] = [3, 2, 1.5]) -> Fit? {
    let index = StarIndex(frame, width: lens.width, height: lens.height)
    let from = rays(ref), to = rays(frame)
    var r = start
    func pairs(_ radius: Double) -> [(Int, Int)] {
      var used = Set<Int>(), out: [(Int, Int)] = []
      // The brightest come first, so they also choose first.
      for k in ref.indices {
        guard let p = lens.pixel(r(from[k])), let i = index.nearest(p.x, p.y, within: radius), used.insert(i).inserted else { continue }
        out.append((k, i))
      }
      return out
    }
    for radius in radii {
      let p = pairs(radius)
      guard p.count >= 5, let next = Rotation.fit(p.map { (from[$0.0], to[$0.1]) }, start: r, scale: 0.4 / lens.focal) else { return nil }
      r = next
    }
    let p = pairs(1.5)
    guard p.count >= max(5, Int(Double(min(ref.count, frame.count)) * 0.2)) else { return nil }
    let error = Double(Stats.median(p.map { k, i in
      let q = lens.pixel(r(from[k]))!
      return Float(hypot(q.x - frame[i].x, q.y - frame[i].y))
    }))
    return error < 0.8 ? Fit(rotation: r, pairs: p, error: error) : nil
  }

  private func learn(_ fit: Fit, _ field: StarField, _ time: Double) {
    let shift = SkyWarp(lens: lens, rotation: fit.rotation).largestShift
    guard abs(shift - lastKeyShift) >= 3, fit.pairs.count >= 25, let ref = reference?.stars else { return }
    lastKeyShift = shift
    keyframes.append((time, fit.rotation, fit.pairs.map { ($0.0, field.stars[$0.1].x, field.stars[$0.1].y) }))
    if keyframes.count > 8 { keyframes.remove(at: keyframes.count % 2 == 1 ? 1 : 3) }

    var views = [LensFit.View(rotation: .identity, fixed: true)]
    var shared: [LensFit.Pair] = []
    for (n, k) in keyframes.enumerated() {
      // The earth turns at a known speed. If the phone has been moved, that says nothing.
      let turned = k.rotation.distance(to: .identity) * .pi / 180, expected = Mosaic.earth * k.time
      views.append(.init(rotation: k.rotation.inverse, fixed: false, angle: abs(turned / expected - 1) < 0.15 ? expected : nil))
      for p in k.pairs { shared.append(.init(a: 0, ax: ref[p.ref].x, ay: ref[p.ref].y, b: n + 1, bx: p.x, by: p.y)) }
    }
    var lenses = [lens]
    guard LensFit.solve(&views, &lenses, shared, told: [told], rounds: 4) else { return }
    lens = lenses[0]
    for n in keyframes.indices { keyframes[n].rotation = views[n + 1].rotation.inverse }
    last = keyframes.last!.rotation
  }
}

/// Finds rotations and the drawing of the lenses together, so that every star lies at one place of the sky in all pictures.
enum LensFit {
  struct View {
    /// Camera to sky.
    var rotation: Rotation
    var fixed: Bool
    var lens = 0
    /// How far it must be turned against the first view, if that is known.
    var angle: Double?
  }
  struct Pair { var a: Int, ax: Double, ay: Double, b: Int, bx: Double, by: Double }

  static func residuals(_ views: [View], _ lenses: [Lens], _ pairs: [Pair]) -> [Double] {
    var out: [Double] = []
    out.reserveCapacity(pairs.count * 3)
    for p in pairs {
      let la = lenses[views[p.a].lens], lb = lenses[views[p.b].lens]
      let d = (views[p.a].rotation(la.ray(p.ax, p.ay)) - views[p.b].rotation(lb.ray(p.bx, p.by))) * min(la.focal, lb.focal)
      out.append(d.x)
      out.append(d.y)
      out.append(d.z)
    }
    return out
  }

  static func lengths(_ r: [Double]) -> [Double] {
    var out: [Double] = []
    out.reserveCapacity(r.count / 3)
    for i in stride(from: 0, to: r.count, by: 3) {
      let v = SIMD3<Double>(r[i], r[i + 1], r[i + 2])
      out.append(dot(v, v).squareRoot())
    }
    return out
  }

  static func solve(_ views: inout [View], _ lenses: inout [Lens], _ pairs: [Pair], told: [Lens], rounds: Int) -> Bool {
    guard pairs.count >= 8 else { return false }
    let free = views.indices.filter { !views[$0].fixed }
    let nl = 3 * lenses.count, size = nl + 3 * free.count

    for _ in 0..<rounds {
      let r0 = residuals(views, lenses, pairs)
      let weight = lengths(r0).map { 1 / (1 + $0 * $0 / 0.5) }
      var columns: [[Double]] = []
      let h = 1e-6
      for l in lenses.indices {
        for k in 0..<3 {
          var changed = lenses
          if k == 0 { changed[l].focal *= 1 + h } else if k == 1 { changed[l].k1 += h } else { changed[l].k2 += h }
          columns.append(zip(residuals(views, changed, pairs), r0).map { ($0 - $1) / h })
        }
      }
      for i in free {
        for k in 0..<3 {
          var v = views, w = SIMD3<Double>.zero
          w[k] = h
          v[i].rotation = Rotation(vector: w).after(views[i].rotation)
          columns.append(zip(residuals(v, lenses, pairs), r0).map { ($0 - $1) / h })
        }
      }
      var ata = [Double](repeating: 0, count: size * size), atb = [Double](repeating: 0, count: size)
      for a in 0..<size {
        columns[a].withUnsafeBufferPointer { ca in
          for b in a..<size {
            columns[b].withUnsafeBufferPointer { cb in
              var s = 0.0
              for k in 0..<r0.count { s += weight[k / 3] * ca[k] * cb[k] }
              ata[a * size + b] = s
              ata[b * size + a] = s
            }
          }
          for k in 0..<r0.count { atb[a] -= weight[k / 3] * ca[k] * r0[k] }
        }
      }
      // What the maker says about the angle of view is about right. With few stars the lens stays near what is known.
      for l in lenses.indices {
        for (k, (spread, away)) in [(0.015, lenses[l].focal / told[l].focal - 1), (0.05, lenses[l].k1 - told[l].k1), (0.015, lenses[l].k2 - told[l].k2)].enumerated() {
          // The reference is one single frame: the errors of its stars are the same in all pairs and do not average out.
          let i = l * 3 + k, w = pow(1 / spread, 2)
          ata[i * size + i] += w
          atb[i] -= w * away
        }
      }
      for (q, i) in free.enumerated() {
        guard let angle = views[i].angle else { continue }
        // Derivative of the angle for a small further turn: along the axis.
        let r = views[i].rotation
        let ax: Double = r.y.z - r.z.y, ay: Double = r.z.x - r.x.z, az: Double = r.x.y - r.y.x
        let axis = SIMD3<Double>(ax, ay, az)
        let n = dot(axis, axis).squareRoot()
        guard n > 1e-9 else { continue }
        let u = axis / n, now = asin(min(1, n / 2)), f = lenses[views[i].lens].focal * 10
        for a in 0..<3 {
          let row = nl + q * 3 + a, pull: Double = f * f * u[a]
          for b in 0..<3 {
            let column = nl + q * 3 + b
            ata[row * size + column] += pull * u[b]
          }
          atb[row] -= pull * (now - angle)
        }
      }
      guard let d = solveLinear(ata, atb), d.allSatisfy(\.isFinite) else { return false }
      for l in lenses.indices {
        lenses[l].focal *= 1 + max(-0.03, min(0.03, d[l * 3]))
        lenses[l].k1 = max(-0.35, min(0.35, lenses[l].k1 + d[l * 3 + 1]))
        lenses[l].k2 = max(-0.2, min(0.2, lenses[l].k2 + d[l * 3 + 2]))
      }
      for (q, i) in free.enumerated() {
        let o = nl + q * 3
        views[i].rotation = Rotation(vector: SIMD3(d[o], d[o + 1], d[o + 2])).after(views[i].rotation)
      }
      if d.map(abs).max()! < 1e-8 { break }
    }
    return true
  }
}

/// Stars sorted into square cells, to find the nearest one quickly.
struct StarIndex {
  let cell = 16.0
  let cols: Int, rows: Int
  var cells: [[Int]]
  let stars: [Star]

  init(_ stars: [Star], width: Int, height: Int) {
    self.stars = stars
    cols = Int(Double(width) / cell) + 1
    rows = Int(Double(height) / cell) + 1
    cells = Array(repeating: [], count: cols * rows)
    for (i, s) in stars.enumerated() {
      let c = Int(s.x / cell), r = Int(s.y / cell)
      if c >= 0, c < cols, r >= 0, r < rows { cells[r * cols + c].append(i) }
    }
  }

  func nearest(_ x: Double, _ y: Double, within radius: Double) -> Int? {
    guard x.isFinite, y.isFinite, abs(x) < 1e6, abs(y) < 1e6 else { return nil }
    let c0 = max(0, Int(((x - radius) / cell).rounded(.down))), c1 = min(cols - 1, Int(((x + radius) / cell).rounded(.down)))
    let r0 = max(0, Int(((y - radius) / cell).rounded(.down))), r1 = min(rows - 1, Int(((y + radius) / cell).rounded(.down)))
    guard c0 <= c1, r0 <= r1 else { return nil }
    var best = radius * radius, found: Int?
    for r in r0...r1 {
      for c in c0...c1 {
        for i in cells[r * cols + c] {
          let dx = stars[i].x - x, dy = stars[i].y - y
          let d = dx * dx + dy * dy
          if d <= best {
            best = d
            found = i
          }
        }
      }
    }
    return found
  }
}
