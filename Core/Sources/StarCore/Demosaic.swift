import Foundation

/// Where the red pixel sits in each 2 x 2 block of the sensor.
public enum BayerPattern: Int, Codable, CaseIterable {
  case rggb = 0, grbg = 1, gbrg = 2, bggr = 3
  public var redX: Int { rawValue & 1 }
  public var redY: Int { rawValue >> 1 }
}

/// The processor's version of the shader `demosaic`. The simulation and the tests use it; the app compares the two.
public enum Demosaic {
  /// Removes single pixels that shine far brighter than everything around them. A star also lights its neighbours.
  public static func removeHotPixels(_ cfa: inout Plane, threshold: Float) {
    let s = cfa
    for y in 2..<(s.height - 2) {
      for x in 2..<(s.width - 2) {
        let v = s[x, y]
        let same = [s[x - 2, y], s[x + 2, y], s[x, y - 2], s[x, y + 2]]
        let top = same.max()!
        let excess = v - top
        guard excess > threshold else { continue }
        let near = max(max(s[x - 1, y], s[x + 1, y]), max(s[x, y - 1], s[x, y + 1]))
        let far = max(max(s[x - 1, y - 2], s[x + 1, y + 2]), max(s[x - 2, y + 1], s[x + 2, y - 1]))
        if near - far < 0.15 * excess { cfa[x, y] = (same.reduce(0, +) - top - same.min()!) / 2 }
      }
    }
  }

  /// Pixels that are a little too bright in every frame. Too weak for `removeHotPixels`, they would draw short lines when the
  /// frames are shifted onto each other. `mean` is the mean of `frames` raw frames, `sigma` the noise of a single one.
  public static func weakHotPixels(mean s: Plane, frames: Int, sigma: Float) -> [Bool] {
    var out = [Bool](repeating: false, count: s.data.count)
    let limit = 4.5 * sigma / Float(max(1, frames)).squareRoot()
    for y in 2..<(s.height - 2) {
      for x in 2..<(s.width - 2) {
        let v = s[x, y]
        let excess = v - max(max(s[x - 2, y], s[x + 2, y]), max(s[x, y - 2], s[x, y + 2]))
        guard excess > limit else { continue }
        // The four neighbours have another colour: compare them with others of theirs.
        let near = s[x - 1, y] + s[x + 1, y] + s[x, y - 1] + s[x, y + 1]
        let far = s[x - 1, y - 2] + s[x + 1, y + 2] + s[x - 2, y + 1] + s[x + 2, y - 1]
        if (near - far) / 4 < 0.12 * excess { out[y * s.width + x] = true }
      }
    }
    return out
  }

  /// Replaces the marked pixels by their neighbours of the same colour.
  public static func repair(_ cfa: inout Plane, _ bad: [Bool]) {
    let s = cfa
    for i in bad.indices where bad[i] {
      let x = i % s.width, y = i / s.width
      cfa.data[i] = (s.clamped(x - 2, y) + s.clamped(x + 2, y) + s.clamped(x, y - 2) + s.clamped(x, y + 2)) / 4
    }
  }

  /// Malvar, He and Cutler: linear, so averaging many frames is the same before and after it.
  public static func malvar(_ c: Plane, pattern: BayerPattern) -> RGBImage {
    var out = RGBImage(width: c.width, height: c.height)
    for y in 0..<c.height {
      for x in 0..<c.width {
        // Mirrored at the edge, so that every place keeps its colour.
        func p(_ dx: Int, _ dy: Int) -> Float {
          var i = x + dx, j = y + dy
          if i < 0 { i = -i }
          if j < 0 { j = -j }
          if i >= c.width { i = 2 * (c.width - 1) - i }
          if j >= c.height { j = 2 * (c.height - 1) - j }
          return c[i, j]
        }
        let v = p(0, 0)
        let h1 = p(-1, 0) + p(1, 0), v1 = p(0, -1) + p(0, 1)
        let h2 = p(-2, 0) + p(2, 0), v2 = p(0, -2) + p(0, 2)
        let d = p(-1, -1) + p(1, -1) + p(-1, 1) + p(1, 1)
        let redColumn = (x + pattern.redX) & 1 == 0, redRow = (y + pattern.redY) & 1 == 0
        let green: Float, horizontal: Float, vertical: Float
        if redColumn == redRow {
          green = (4 * v + 2 * (h1 + v1) - (h2 + v2)) / 8
          let other = (6 * v + 2 * d - 1.5 * (h2 + v2)) / 8
          out.r[x, y] = redRow ? v : other
          out.g[x, y] = green
          out.b[x, y] = redRow ? other : v
        } else {
          horizontal = (5 * v + 4 * h1 - d - h2 + 0.5 * v2) / 8
          vertical = (5 * v + 4 * v1 - d - v2 + 0.5 * h2) / 8
          out.r[x, y] = redRow ? horizontal : vertical
          out.g[x, y] = v
          out.b[x, y] = redRow ? vertical : horizontal
        }
      }
    }
    return out
  }
}
