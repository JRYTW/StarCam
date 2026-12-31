import Foundation

/// One channel of float pixels, row by row.
public struct Plane {
  public let width: Int
  public let height: Int
  public var data: [Float]

  public init(width: Int, height: Int, fill: Float = 0) {
    self.width = width
    self.height = height
    data = [Float](repeating: fill, count: width * height)
  }

  public init(width: Int, height: Int, data: [Float]) {
    precondition(data.count == width * height)
    self.width = width
    self.height = height
    self.data = data
  }

  @inlinable public subscript(x: Int, y: Int) -> Float {
    get { data[y * width + x] }
    set { data[y * width + x] = newValue }
  }

  @inlinable public func clamped(_ x: Int, _ y: Int) -> Float {
    data[min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)]
  }

  /// Averages `factor` x `factor` blocks. Incomplete blocks at the right and bottom are dropped.
  public func binned(_ factor: Int) -> Plane {
    guard factor > 1 else { return self }
    let w = width / factor, h = height / factor
    var out = Plane(width: w, height: h)
    let scale = 1 / Float(factor * factor)
    data.withUnsafeBufferPointer { src in
      out.data.withUnsafeMutableBufferPointer { dst in
        for y in 0..<h {
          for x in 0..<w {
            var sum: Float = 0
            for j in 0..<factor {
              let row = (y * factor + j) * width + x * factor
              for i in 0..<factor { sum += src[row + i] }
            }
            dst[y * w + x] = sum * scale
          }
        }
      }
    }
    return out
  }
}

/// Three channels of linear light.
public struct RGBImage {
  public var r: Plane, g: Plane, b: Plane
  public var width: Int { r.width }
  public var height: Int { r.height }

  public init(width: Int, height: Int) {
    r = Plane(width: width, height: height)
    g = r
    b = r
  }

  public init(r: Plane, g: Plane, b: Plane) {
    self.r = r
    self.g = g
    self.b = b
  }

  /// Weights of a night exposure: green carries most of the signal, but the others are not thrown away.
  public var luminance: Plane {
    var out = Plane(width: width, height: height)
    for i in 0..<out.data.count { out.data[i] = 0.25 * r.data[i] + 0.5 * g.data[i] + 0.25 * b.data[i] }
    return out
  }

  public func binned(_ f: Int) -> RGBImage { RGBImage(r: r.binned(f), g: g.binned(f), b: b.binned(f)) }
}

public enum Stats {
  /// The value below which the fraction `q` of the values lies. Reorders nothing of the caller.
  public static func percentile(_ values: [Float], _ q: Double) -> Float {
    guard !values.isEmpty else { return 0 }
    var v = values
    return select(&v, min(max(Int(Double(v.count - 1) * q + 0.5), 0), v.count - 1))
  }

  public static func median(_ values: [Float]) -> Float { percentile(values, 0.5) }

  /// Median and the standard deviation estimated from the median absolute deviation; stars do not disturb either.
  public static func robust(_ values: [Float]) -> (median: Float, sigma: Float) {
    let m = median(values)
    return (m, 1.4826 * median(values.map { abs($0 - m) }))
  }

  /// Quickselect.
  static func select(_ v: inout [Float], _ k: Int) -> Float {
    v.withUnsafeMutableBufferPointer { p in
      var lo = 0, hi = p.count - 1
      while lo < hi {
        let pivot = p[(lo + hi) / 2]
        var i = lo, j = hi
        while i <= j {
          while p[i] < pivot { i += 1 }
          while p[j] > pivot { j -= 1 }
          if i <= j {
            p.swapAt(i, j)
            i += 1
            j -= 1
          }
        }
        if k <= j { hi = j } else if k >= i { lo = i } else { break }
      }
      return p[k]
    }
  }
}
