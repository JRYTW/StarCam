import Foundation

public enum Matrix3 {
  public static func multiply(_ a: [Double], _ b: [Double]) -> [Double] {
    var c = [Double](repeating: 0, count: 9)
    for i in 0..<3 { for j in 0..<3 { for k in 0..<3 { c[i * 3 + j] += a[i * 3 + k] * b[k * 3 + j] } } }
    return c
  }

  public static func inverse(_ m: [Double]) -> [Double]? {
    let c0 = m[4] * m[8] - m[5] * m[7], c1 = m[5] * m[6] - m[3] * m[8], c2 = m[3] * m[7] - m[4] * m[6]
    let det = m[0] * c0 + m[1] * c1 + m[2] * c2
    guard abs(det) > 1e-14 else { return nil }
    return [
      c0, m[2] * m[7] - m[1] * m[8], m[1] * m[5] - m[2] * m[4],
      c1, m[0] * m[8] - m[2] * m[6], m[2] * m[3] - m[0] * m[5],
      c2, m[1] * m[6] - m[0] * m[7], m[0] * m[4] - m[1] * m[3],
    ].map { $0 / det }
  }

  public static func apply(_ m: [Double], _ v: [Double]) -> [Double] {
    (0..<3).map { m[$0 * 3] * v[0] + m[$0 * 3 + 1] * v[1] + m[$0 * 3 + 2] * v[2] }
  }

  /// Rotation by the vector `w`: its direction is the axis, its length the angle.
  public static func rotation(_ w: [Double]) -> [Double] {
    let t = (w[0] * w[0] + w[1] * w[1] + w[2] * w[2]).squareRoot()
    guard t > 1e-15 else { return [1, 0, 0, 0, 1, 0, 0, 0, 1] }
    let (x, y, z) = (w[0] / t, w[1] / t, w[2] / t)
    let c = cos(t), s = sin(t), k = 1 - cos(t)
    return [
      c + x * x * k, x * y * k - z * s, x * z * k + y * s,
      y * x * k + z * s, c + y * y * k, y * z * k - x * s,
      z * x * k - y * s, z * y * k + x * s, c + z * z * k,
    ]
  }
}

/// Solves a symmetric or general system by elimination with pivoting; `a` is row by row.
func solveLinear(_ a: [Double], _ b: [Double]) -> [Double]? {
  let n = b.count
  var a = a, b = b
  for c in 0..<n {
    var p = c
    for r in (c + 1)..<max(n, c + 1) where abs(a[r * n + c]) > abs(a[p * n + c]) { p = r }
    guard abs(a[p * n + c]) > 1e-13 else { return nil }
    if p != c {
      for k in 0..<n { a.swapAt(p * n + k, c * n + k) }
      b.swapAt(p, c)
    }
    for r in (c + 1)..<max(n, c + 1) {
      let f = a[r * n + c] / a[c * n + c]
      if f == 0 { continue }
      for k in c..<n { a[r * n + k] -= f * a[c * n + k] }
      b[r] -= f * b[c]
    }
  }
  var x = [Double](repeating: 0, count: n)
  for r in stride(from: n - 1, through: 0, by: -1) {
    var s = b[r]
    for k in (r + 1)..<max(n, r + 1) { s -= a[r * n + k] * x[k] }
    x[r] = s / a[r * n + r]
  }
  return x
}
