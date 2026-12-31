import Foundation

public struct Star: Equatable {
  public var x: Double
  public var y: Double
  public var flux: Float
  public var peak: Float
  /// Half-flux radius in pixels of the plane that was searched: the smaller, the better the focus.
  public var hfr: Float

  public init(x: Double, y: Double, flux: Float, peak: Float = 0, hfr: Float = 1) {
    self.x = x
    self.y = y
    self.flux = flux
    self.peak = peak
    self.hfr = hfr
  }
}

public struct StarField {
  public var stars: [Star]
  /// Typical brightness of the empty sky, and its noise, in the units of the plane.
  public var background: Float
  public var noise: Float

  public init(stars: [Star], background: Float = 0, noise: Float = 0) {
    self.stars = stars
    self.background = background
    self.noise = noise
  }

  /// Median over the brighter half: faint stars are mostly noise at the edge of the aperture.
  public var medianHFR: Float? {
    let bright = stars.prefix(max(5, stars.count / 2)).map(\.hfr)
    return bright.count >= 3 ? Stats.median(bright) : nil
  }
}

public struct StarDetector {
  /// How far above the noise a star has to stand.
  public var threshold: Float = 5
  public var maxStars = 400
  public var tile = 32

  public init() {}

  /// `usable` says whether a pixel may hold a star (false on the ground).
  public func detect(in plane: Plane, usable: ((Int, Int) -> Bool)? = nil) -> StarField {
    let w = plane.width, h = plane.height
    guard w >= 32, h >= 32 else { return StarField(stars: []) }
    let grid = BackgroundGrid(plane, tile: tile)
    let smooth = Self.smoothed(plane)
    var found: [Star] = []
    let margin = 6

    smooth.data.withUnsafeBufferPointer { s in
      for y in margin..<(h - margin) {
        let floor = grid.floor(y)
        for x in margin..<(w - margin) {
          let i = y * w + x
          let v = s[i]
          // The cheap test first: nearly every pixel fails it.
          let cell = x / grid.tile
          let rough = min(floor[min(cell, floor.count - 1)], floor[min(cell + 1, floor.count - 1)])
          guard v > rough else { continue }
          guard v >= s[i - 1], v > s[i + 1], v >= s[i - w], v > s[i + w],
                v >= s[i - w - 1], v >= s[i - w + 1], v > s[i + w - 1], v > s[i + w + 1] else { continue }
          let (bg, sigma) = grid.value(x, y)
          // Smoothing with 1-2-1 lowers white noise to 3/8.
          guard v - bg > threshold * sigma * 0.375 else { continue }
          if let usable, !usable(x, y) { continue }
          if let star = Self.measure(plane, x, y, bg, sigma) { found.append(star) }
        }
      }
    }
    found.sort { $0.flux > $1.flux }
    if found.count > maxStars { found.removeLast(found.count - maxStars) }
    return StarField(stars: found, background: grid.typicalLevel, noise: grid.typicalSigma)
  }

  static func measure(_ p: Plane, _ cx: Int, _ cy: Int, _ bg: Float, _ sigma: Float) -> Star? {
    let peak = p[cx, cy] - bg
    // One lonely bright pixel is a hot pixel. The light of a star always reaches its neighbours.
    let around = (p[cx - 1, cy] + p[cx + 1, cy] + p[cx, cy - 1] + p[cx, cy + 1]) - 4 * bg
    guard around > 0.12 * peak, around > 2 * sigma else { return nil }

    // Centre of mass with a Gaussian window that follows the centre.
    var x = Double(cx), y = Double(cy)
    for _ in 0..<4 {
      var sx = 0.0, sy = 0.0, sum = 0.0
      let ix = Int(x.rounded()), iy = Int(y.rounded())
      for j in (iy - 3)...(iy + 3) {
        for i in (ix - 3)...(ix + 3) {
          let dx = Double(i) - x, dy = Double(j) - y
          let v = Double(p.clamped(i, j) - bg) * exp(-(dx * dx + dy * dy) / (2 * 1.5 * 1.5))
          sx += v * dx
          sy += v * dy
          sum += v
        }
      }
      guard sum > 0 else { return nil }
      // The window pulls towards its own centre; the factor 2 undoes that for a star about as wide as the window.
      let mx = max(-1, min(1, 2 * sx / sum)), my = max(-1, min(1, 2 * sy / sum))
      x += mx
      y += my
      if abs(x - Double(cx)) > 2 || abs(y - Double(cy)) > 2 { return nil }
      if mx * mx + my * my < 1e-6 { break }
    }

    var flux: Float = 0, moment: Float = 0
    let ix = Int(x.rounded()), iy = Int(y.rounded())
    for j in (iy - 5)...(iy + 5) {
      for i in (ix - 5)...(ix + 5) {
        let d = Float(hypot(Double(i) - x, Double(j) - y))
        guard d <= 5 else { continue }
        let v = p.clamped(i, j) - bg
        flux += v
        moment += v * d
      }
    }
    guard flux > 0 else { return nil }
    return Star(x: x, y: y, flux: flux, peak: peak, hfr: max(0.3, min(5, moment / flux)))
  }

  static func smoothed(_ p: Plane) -> Plane {
    let w = p.width, h = p.height
    var tmp = p, out = p
    p.data.withUnsafeBufferPointer { s in
      tmp.data.withUnsafeMutableBufferPointer { d in
        for y in 0..<h {
          let row = y * w
          for x in 1..<(w - 1) { d[row + x] = 0.25 * s[row + x - 1] + 0.5 * s[row + x] + 0.25 * s[row + x + 1] }
        }
      }
    }
    tmp.data.withUnsafeBufferPointer { s in
      out.data.withUnsafeMutableBufferPointer { d in
        for i in w..<(w * (h - 1)) { d[i] = 0.25 * s[i - w] + 0.5 * s[i] + 0.25 * s[i + w] }
      }
    }
    return out
  }
}

/// Brightness and noise of the background, measured per tile and interpolated between the tiles.
struct BackgroundGrid {
  let tile: Int
  let cols: Int, rows: Int
  var level: [Float], sigma: [Float]

  init(_ p: Plane, tile: Int) {
    self.tile = tile
    cols = max(1, p.width / tile)
    rows = max(1, p.height / tile)
    level = []
    sigma = []
    level.reserveCapacity(cols * rows)
    sigma.reserveCapacity(cols * rows)
    var sample: [Float] = []
    for r in 0..<rows {
      for c in 0..<cols {
        sample.removeAll(keepingCapacity: true)
        // Every second pixel is plenty for a median.
        for y in stride(from: r * tile, to: (r + 1) * tile, by: 2) {
          for x in stride(from: c * tile + (y / 2) % 2, to: (c + 1) * tile, by: 2) where x < p.width && y < p.height {
            sample.append(p[x, y])
          }
        }
        let s = Stats.robust(sample)
        level.append(s.median)
        sigma.append(max(s.sigma, 1e-6))
      }
    }
  }

  var typicalLevel: Float { Stats.median(level) }
  var typicalSigma: Float { Stats.median(sigma) }

  func value(_ x: Int, _ y: Int) -> (Float, Float) {
    let fx = max(0, min(Float(cols - 1), (Float(x) + 0.5) / Float(tile) - 0.5))
    let fy = max(0, min(Float(rows - 1), (Float(y) + 0.5) / Float(tile) - 0.5))
    let c = min(Int(fx), max(0, cols - 2)), r = min(Int(fy), max(0, rows - 2))
    let c1 = min(c + 1, cols - 1), r1 = min(r + 1, rows - 1)
    let tx = fx - Float(c), ty = fy - Float(r)
    func mix(_ a: [Float]) -> Float {
      let top = a[r * cols + c] * (1 - tx) + a[r * cols + c1] * tx
      let bottom = a[r1 * cols + c] * (1 - tx) + a[r1 * cols + c1] * tx
      return top * (1 - ty) + bottom * ty
    }
    return (mix(level), mix(sigma))
  }

  /// A lower bound for each column of tiles at the height `y`, for the quick test.
  func floor(_ y: Int) -> [Float] {
    let r = min(y / tile, rows - 1)
    let lo = max(0, r - 1), hi = min(rows - 1, r + 1)
    var out = [Float](repeating: .infinity, count: cols)
    for k in lo...hi {
      for c in 0..<cols {
        for n in max(0, c - 1)...min(cols - 1, c + 1) { out[c] = min(out[c], level[k * cols + n]) }
      }
    }
    return out
  }
}
