import Foundation

public struct Streak: Equatable, Codable {
  public var x0: Double, y0: Double, x1: Double, y1: Double
  /// Mean brightness above the sky, in sigma.
  public var strength: Float
  public var length: Double { hypot(x1 - x0, y1 - y0) }

  public init(x0: Double, y0: Double, x1: Double, y1: Double, strength: Float) {
    self.x0 = x0
    self.y0 = y0
    self.x1 = x1
    self.y1 = y1
    self.strength = strength
  }

  /// Whether `other` continues this one, as the track of a satellite or an aeroplane does from frame to frame.
  func continues(_ other: Streak) -> Bool {
    let dx = x1 - x0, dy = y1 - y0
    let n = max(length, 1e-6)
    let ends = [(other.x0, other.y0), (other.x1, other.y1)]
    let offLine = ends.map { abs(($0.0 - x0) * dy - ($0.1 - y0) * dx) / n }.max()!
    let gap = ends.flatMap { e in [hypot(e.0 - x0, e.1 - y0), hypot(e.0 - x1, e.1 - y1)] }.min()!
    return offLine < 4 + 0.1 * n && gap < 1.5 * max(length, other.length) + 10
  }
}

/// Looks for lines of light that are in one frame only.
public final class MeteorDetector {
  public struct Event: Equatable {
    public var frame: Int
    public var streak: Streak
  }

  public var threshold: Float = 5
  public var minLength = 12.0
  private var previous: Plane?
  private var pending: (frame: Int, streaks: [Streak])?
  private var earlier: [Streak] = []

  public init() {}

  /// Pass every frame. The answer is about the frame before: only then is it clear that the light has not gone on.
  public func add(_ luminance: Plane, frame: Int) -> [Event] {
    defer { previous = luminance }
    guard let previous, previous.width == luminance.width else { return [] }
    let now = streaks(luminance, previous)
    var events: [Event] = []
    if let pending {
      for s in pending.streaks where !now.contains(where: { s.continues($0) }) && !earlier.contains(where: { s.continues($0) }) {
        events.append(Event(frame: pending.frame, streak: s))
      }
      earlier = pending.streaks
    }
    pending = (frame, now)
    return events
  }

  /// The last frame has no successor.
  public func finish() -> [Event] {
    defer { pending = nil }
    guard let pending else { return [] }
    return pending.streaks.filter { s in !earlier.contains { s.continues($0) } }.map { Event(frame: pending.frame, streak: $0) }
  }

  func streaks(_ now: Plane, _ before: Plane) -> [Streak] {
    let w = now.width, h = now.height
    var diff = now
    for i in 0..<diff.data.count { diff.data[i] -= before.data[i] }
    let s = Stats.robust(stride(from: 0, to: diff.data.count, by: 7).map { diff.data[$0] })
    let smooth = StarDetector.smoothed(diff)
    let limit = s.median + threshold * max(s.sigma, 1e-7) * 0.375
    var seen = [Bool](repeating: false, count: w * h)
    var out: [Streak] = []
    var stack: [Int] = []
    for start in 0..<(w * h) where !seen[start] && smooth.data[start] > limit {
      // Everything connected, with small gaps allowed.
      var points: [(Double, Double)] = []
      var light: Float = 0
      stack = [start]
      seen[start] = true
      while let i = stack.popLast() {
        let x = i % w, y = i / w
        points.append((Double(x), Double(y)))
        light += smooth.data[i] - s.median
        for ny in max(0, y - 2)...min(h - 1, y + 2) {
          for nx in max(0, x - 2)...min(w - 1, x + 2) {
            let k = ny * w + nx
            if !seen[k], smooth.data[k] > limit {
              seen[k] = true
              stack.append(k)
            }
          }
        }
      }
      guard points.count >= 8, points.count < w * h / 50 else { continue }
      let n = Double(points.count)
      let mx = points.reduce(0) { $0 + $1.0 } / n, my = points.reduce(0) { $0 + $1.1 } / n
      var xx = 0.0, yy = 0.0, xy = 0.0
      for p in points {
        xx += (p.0 - mx) * (p.0 - mx)
        yy += (p.1 - my) * (p.1 - my)
        xy += (p.0 - mx) * (p.1 - my)
      }
      let angle = 0.5 * atan2(2 * xy, xx - yy), c = cos(angle), sn = sin(angle)
      var lo = 0.0, hi = 0.0, side = 0.0
      for p in points {
        let t = (p.0 - mx) * c + (p.1 - my) * sn
        lo = min(lo, t)
        hi = max(hi, t)
        side += pow((p.1 - my) * c - (p.0 - mx) * sn, 2)
      }
      let width = 2 * (side / n).squareRoot() + 1
      guard hi - lo >= minLength, (hi - lo) / width > 4 else { continue }
      out.append(Streak(x0: mx + lo * c, y0: my + lo * sn, x1: mx + hi * c, y1: my + hi * sn, strength: light / Float(n) / max(s.sigma, 1e-7)))
    }
    return out
  }
}
