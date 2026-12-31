import Foundation

/// The direction in the stored picture that points to the sky.
public enum UpDirection: Int, Codable {
  case top = 0, right, bottom, left

  /// `x` and `y`: direction of gravity in the picture, y downwards.
  public init(gravityX x: Double, gravityY y: Double) {
    if abs(x) > abs(y) { self = x > 0 ? .left : .right } else { self = y >= 0 ? .top : .bottom }
  }
}

public enum Horizon {
  /// The share of sky per pixel, or nil if there is no ground in the picture.
  ///
  /// The ground at night is a dark area at the bottom, so one line is looked for: in each column the strongest step from bright
  /// to dark, with neighbouring columns at nearly the same height. Trees and roofs are then cut out by their brightness.
  public static func detect(_ luminance: Plane, up: UpDirection = .top) -> Plane? {
    let p = rotate(luminance, up)
    let w = p.width, h = p.height
    guard w >= 16, h >= 24 else { return nil }
    // Sums from the top down, to average over any stretch of a column.
    var sums = [Float](repeating: 0, count: w * (h + 1))
    let top = Stats.percentile(p.data, 0.97)
    for x in 0..<w { for y in 0..<h { sums[(y + 1) * w + x] = sums[y * w + x] + min(p[x, y], top) } }
    func mean(_ x: Int, _ a: Int, _ b: Int) -> Float {
      let a = max(0, a), b = min(h, b)
      return a < b ? (sums[b * w + x] - sums[a * w + x]) / Float(b - a) : 0
    }
    let reach = max(4, h / 12), margin = max(3, h / 20)
    let level = max(Stats.median(p.data), 1e-6)
    var gain = Plane(width: w, height: h, fill: -1e6)
    for x in 0..<w {
      for y in margin..<(h - margin) {
        gain[x, y] = (mean(x, y - reach, y) - mean(x, y, y + reach)) / level
      }
    }
    // The best path from the left to the right.
    var score = gain
    var from = [Int](repeating: 0, count: w * h)
    let maxStep = max(3, h / 20)
    for x in 1..<w {
      for y in margin..<(h - margin) {
        var best = -Float.infinity, at = y
        for q in max(margin, y - maxStep)...min(h - margin - 1, y + maxStep) {
          let v = score[x - 1, q] - 0.02 * Float(abs(q - y))
          if v > best {
            best = v
            at = q
          }
        }
        score[x, y] = gain[x, y] + best
        from[y * w + x] = at
      }
    }
    var line = [Int](repeating: 0, count: w)
    line[w - 1] = (margin..<(h - margin)).max { score[w - 1, $0] < score[w - 1, $1] }!
    for x in stride(from: w - 1, to: 0, by: -1) { line[x - 1] = from[line[x] * w + x] }

    let contrast = (0..<w).map { gain[$0, line[$0]] }
    guard Stats.median(contrast) > 0.15 else { return nil }

    var mask = Plane(width: w, height: h)
    let band = max(4, h / 8)
    for x in 0..<w {
      let y0 = line[x]
      var sky: Float = 0, ground: Float = 0
      for k in max(0, x - 6)...min(w - 1, x + 6) {
        sky += mean(k, line[k] - 2 * reach, line[k] - 2)
        ground += mean(k, line[k] + 2, line[k] + 2 * reach)
      }
      let count = Float(min(w - 1, x + 6) - max(0, x - 6) + 1)
      sky /= count
      ground /= count
      for y in 0..<h {
        if y < y0 - band {
          mask[x, y] = 1
        } else if y > y0 + 2 {
          mask[x, y] = 0
        } else {
          mask[x, y] = sky > ground ? smoothstep(0.35, 0.65, (p[x, y] - ground) / (sky - ground)) : (y < y0 ? 1 : 0)
        }
      }
    }
    return rotateBack(blurred(mask), up, width: luminance.width, height: luminance.height)
  }

  /// For a phone that lies on its face and looks straight up: trees and roofs are dark areas that reach in from the edge.
  /// The share of sky per pixel, or nil if the view is free.
  public static func obstructions(_ luminance: Plane) -> Plane? {
    var p = blurred(luminance)
    let w = p.width, h = p.height
    // Lenses darken their corners; that is no tree.
    for y in 0..<h {
      for x in 0..<w {
        let u = Float(2 * x + 1 - w), v = Float(2 * y + 1 - h)
        p[x, y] *= 1 + 0.9 * (u * u + v * v) / Float(w * w + h * h)
      }
    }
    // The sky is measured in the middle, and as it is brighter towards a town it may only be darker than half of that.
    var middle: [Float] = []
    for y in h / 4..<(3 * h / 4) { for x in w / 4..<(3 * w / 4) { middle.append(p[x, y]) } }
    let sky = Stats.robust(middle)
    guard sky.median > 0, sky.sigma < sky.median else { return nil }
    let limit = max(0.5 * sky.median, 1e-6)
    var dark = [Bool](repeating: false, count: w * h), stack: [Int] = []
    func visit(_ x: Int, _ y: Int) {
      let i = y * w + x
      if !dark[i], p.data[i] < limit {
        dark[i] = true
        stack.append(i)
      }
    }
    for x in 0..<w { visit(x, 0); visit(x, h - 1) }
    for y in 0..<h { visit(0, y); visit(w - 1, y) }
    while let i = stack.popLast() {
      let x = i % w, y = i / w
      if x > 0 { visit(x - 1, y) }
      if x < w - 1 { visit(x + 1, y) }
      if y > 0 { visit(x, y - 1) }
      if y < h - 1 { visit(x, y + 1) }
    }
    let count = dark.reduce(0) { $0 + ($1 ? 1 : 0) }
    // Dark corners belong to the lens. More than two thirds would be a phone under a roof.
    guard count > w * h / 50, count < w * h * 2 / 3 else { return nil }
    return blurred(Plane(width: w, height: h, data: dark.map { $0 ? 0 : 1 }))
  }

  /// A straight line drawn by hand: heights at the left and right edge as shares of the height, 0 at the top.
  public static func straight(width: Int, height: Int, left: Double, right: Double, up: UpDirection = .top) -> Plane {
    let turned = up == .left || up == .right
    let w = turned ? height : width, h = turned ? width : height
    var m = Plane(width: w, height: h)
    for x in 0..<w {
      let y0 = (left + (right - left) * Double(x) / Double(max(1, w - 1))) * Double(h)
      for y in 0..<h { m[x, y] = 1 - smoothstep(-1.5, 1.5, Float(Double(y) + 0.5 - y0)) }
    }
    return rotateBack(m, up, width: width, height: height)
  }

  static func smoothstep(_ a: Float, _ b: Float, _ v: Float) -> Float {
    let t = min(max((v - a) / (b - a), 0), 1)
    return t * t * (3 - 2 * t)
  }

  static func blurred(_ m: Plane) -> Plane {
    var out = m
    for y in 0..<m.height {
      for x in 0..<m.width {
        var s: Float = 0
        for j in -1...1 { for i in -1...1 { s += m.clamped(x + i, y + j) } }
        out[x, y] = s / 9
      }
    }
    return out
  }

  /// Turns the picture so that the sky is at the top.
  static func rotate(_ p: Plane, _ up: UpDirection) -> Plane {
    let turned = up == .left || up == .right
    var out = Plane(width: turned ? p.height : p.width, height: turned ? p.width : p.height)
    for y in 0..<out.height { for x in 0..<out.width { let s = source(x, y, p.width, p.height, up); out[x, y] = p[s.0, s.1] } }
    return out
  }

  static func rotateBack(_ m: Plane, _ up: UpDirection, width: Int, height: Int) -> Plane {
    var out = Plane(width: width, height: height)
    for y in 0..<m.height { for x in 0..<m.width { let s = source(x, y, width, height, up); out[s.0, s.1] = m[x, y] } }
    return out
  }

  private static func source(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ up: UpDirection) -> (Int, Int) {
    switch up {
    case .top: return (x, y)
    case .bottom: return (w - 1 - x, h - 1 - y)
    case .left: return (y, h - 1 - x)
    case .right: return (w - 1 - y, x)
    }
  }
}
