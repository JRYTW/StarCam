import Foundation

/// What the rejection of outliers has to know about a frame. The shader gets the same values.
public struct NoiseModel {
  /// Brightness of the empty sky, and the noise there, per pixel.
  public var background: Float
  public var sigma: Float
  /// Outliers further away than this many sigma are left out; 0 keeps everything.
  public var kappa: Float

  public init(background: Float, sigma: Float, kappa: Float = 3.5) {
    self.background = background
    self.sigma = sigma
    self.kappa = kappa
  }

  /// Variance expected at the brightness `l`: read noise, photon noise, and what a tiny misalignment does to a star.
  @inlinable public func variance(_ l: Float) -> Float {
    let excess = max(0, l - background)
    return sigma * sigma * (1 + excess / max(background, 1e-3)) + (0.2 * excess) * (0.2 * excess)
  }
}

/// A running mean that notices satellites, aeroplanes and hot pixels, and leaves them out.
///
/// The processor's version of the shader `accumulateMean`.
public struct MeanStack {
  public var mean: RGBImage
  public var weight: Plane
  public var variance: Plane

  public init(width: Int, height: Int) {
    mean = RGBImage(width: width, height: height)
    weight = Plane(width: width, height: height)
    variance = weight
  }

  /// `mask` holds the share of sky per pixel of the frame; the ground must not be smeared over the sky.
  public mutating func add(_ f: RGBImage, warp: SkyWarp? = nil, mask: Plane? = nil, noise: NoiseModel) {
    let grid = warp.map { WarpGrid($0) }
    for y in 0..<mean.height {
      for x in 0..<mean.width {
        var c = (r: f.r[x, y], g: f.g[x, y], b: f.b[x, y])
        var w: Float = 1
        if let grid {
          let p = grid.at(x, y)
          guard p.x >= 1, p.y >= 1, p.x < Float(f.width - 2), p.y < Float(f.height - 2) else { continue }
          c = Resample.cubic(f, p.x, p.y)
          if let mask { w = Resample.mask(mask, p.x, p.y, f.width, f.height) }
        } else if let mask {
          w = Resample.mask(mask, Float(x), Float(y), f.width, f.height)
        }
        guard w > 0.01 else { continue }
        step(y * mean.width + x, c, w, noise)
      }
    }
  }

  private mutating func step(_ i: Int, _ c: (r: Float, g: Float, b: Float), _ w: Float, _ noise: NoiseModel) {
    let n = weight.data[i]
    func start() {
      mean.r.data[i] = c.r
      mean.g.data[i] = c.g
      mean.b.data[i] = c.b
      weight.data[i] = w
      variance.data[i] = 0
    }
    if n <= 0 { return start() }
    let l = 0.25 * c.r + 0.5 * c.g + 0.25 * c.b
    let m = 0.25 * mean.r.data[i] + 0.5 * mean.g.data[i] + 0.25 * mean.b.data[i]
    let d = l - m
    if noise.kappa > 0 {
      let model = noise.variance(m)
      let limit = noise.kappa * (n < 8 ? model : max(model, variance.data[i])).squareRoot()
      // A weak hot pixel shows in one colour only, and the mean of all colours would hide it.
      let single = max(c.r - mean.r.data[i], max(c.g - mean.g.data[i], c.b - mean.b.data[i]))
      if d > limit || single > 1.8 * limit { return }
      if d < -limit {
        // Whatever is much too bright came first: a satellite in one of the first frames. Begin again without it.
        if n < 8 { start() }
        return
      }
    }
    let k = w / (n + w)
    mean.r.data[i] += (c.r - mean.r.data[i]) * k
    mean.g.data[i] += (c.g - mean.g.data[i]) * k
    mean.b.data[i] += (c.b - mean.b.data[i]) * k
    let after = m + d * k
    variance.data[i] += (d * (l - after) - variance.data[i]) * k
    weight.data[i] = n + w
  }
}

/// The brightest value of every pixel: star trails, light trails, fireworks. `keep` below 1 lets old light fade (comet tails).
public struct LightenStack {
  public var image: RGBImage
  public init(width: Int, height: Int) { image = RGBImage(width: width, height: height) }

  public mutating func add(_ f: RGBImage, keep: Float = 1) {
    for i in 0..<image.r.data.count {
      image.r.data[i] = max(image.r.data[i] * keep, f.r.data[i])
      image.g.data[i] = max(image.g.data[i] * keep, f.g.data[i])
      image.b.data[i] = max(image.b.data[i] * keep, f.b.data[i])
    }
  }
}

public enum Resample {
  /// Catmull-Rom over 4 x 4 pixels, held near the range of the inner four so that bright stars get no dark rings.
  public static func cubic(_ f: RGBImage, _ x: Float, _ y: Float) -> (r: Float, g: Float, b: Float) {
    let ix = Int(x.rounded(.down)), iy = Int(y.rounded(.down))
    let wx = weights(x - Float(ix)), wy = weights(y - Float(iy))
    func one(_ p: Plane) -> Float {
      var sum: Float = 0, lo = Float.infinity, hi = -Float.infinity
      for j in 0..<4 {
        var row: Float = 0
        for i in 0..<4 {
          let v = p.clamped(ix + i - 1, iy + j - 1)
          row += v * wx[i]
          if i == 1 || i == 2, j == 1 || j == 2 {
            lo = min(lo, v)
            hi = max(hi, v)
          }
        }
        sum += row * wy[j]
      }
      let slack = 0.25 * (hi - lo)
      return min(max(sum, lo - slack), hi + slack)
    }
    return (one(f.r), one(f.g), one(f.b))
  }

  static func weights(_ t: Float) -> [Float] {
    let t2 = t * t, t3 = t2 * t
    return [-0.5 * t + t2 - 0.5 * t3, 1 - 2.5 * t2 + 1.5 * t3, 0.5 * t + 2 * t2 - 1.5 * t3, -0.5 * t2 + 0.5 * t3]
  }

  /// A small mask read at a place of the large frame.
  public static func mask(_ m: Plane, _ x: Float, _ y: Float, _ width: Int, _ height: Int) -> Float {
    linear(m, (x + 0.5) * Float(m.width) / Float(width) - 0.5, (y + 0.5) * Float(m.height) / Float(height) - 0.5)
  }

  public static func linear(_ m: Plane, _ x: Float, _ y: Float) -> Float {
    let fx = x.rounded(.down), fy = y.rounded(.down)
    let tx = x - fx, ty = y - fy, i = Int(fx), j = Int(fy)
    let top = m.clamped(i, j) * (1 - tx) + m.clamped(i + 1, j) * tx
    let bottom = m.clamped(i, j + 1) * (1 - tx) + m.clamped(i + 1, j + 1) * tx
    return top * (1 - ty) + bottom * ty
  }
}
