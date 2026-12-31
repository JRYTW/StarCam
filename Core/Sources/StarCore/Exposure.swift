import Foundation

public enum ExposureMath {
  /// How long a star stays within `pixels` pixels. `focal` in pixels of the full picture; the celestial equator is the worst case.
  public static func longestWithoutTrail(focal: Double, pixels: Double = 1.5, declination: Double = 0) -> Double {
    pixels / (focal * 7.2921e-5 * max(0.05, cos(declination * .pi / 180)))
  }

  /// The rule of photographers for full-frame focal lengths: 35 · f-number + 30 · pixel size in µm, over the focal length in mm.
  public static func npf(aperture: Double, pixel: Double, focal: Double) -> Double { (35 * aperture + 30 * pixel) / focal }

  /// ISO for the next frame so that the empty sky is above the read noise and the stars do not burn out.
  /// `background` is the brightness of the sky as a share of full scale at `iso`.
  public static func suggestedISO(background: Float, iso: Float, range: ClosedRange<Float>, target: Float = 0.06) -> Float {
    guard background > 0 else { return min(range.upperBound, 6400) }
    // In a dark place the sky never reaches the target; more than 6400 only costs highlights.
    return min(max(iso * target / background, range.lowerBound), min(range.upperBound, 6400))
  }

  /// Improvement of the signal over the noise by `n` frames, in stops.
  public static func gain(frames n: Int) -> Double { 0.5 * log2(Double(max(1, n))) }
}

/// Finds the lens position at which the stars are smallest.
public struct FocusSweep {
  public struct Sample: Equatable { public var position: Float, hfr: Float, count: Int; public init(position: Float, hfr: Float, count: Int) { self.position = position; self.hfr = hfr; self.count = count } }
  public private(set) var samples: [Sample] = []
  public init() {}

  /// Infinity is near the end of the range, but not exactly at it.
  public static let coarse: [Float] = [0.70, 0.75, 0.80, 0.85, 0.90, 0.95, 1.0]

  public mutating func add(_ s: Sample) { samples.append(s) }

  private var usable: [Sample] {
    let most = samples.map(\.count).max() ?? 0
    return samples.filter { $0.count >= max(4, most / 4) }
  }

  public var fine: [Float] {
    guard let b = usable.min(by: { $0.hfr < $1.hfr }) else { return [] }
    return [-0.03, -0.015, 0.015, 0.03].map { b.position + $0 }.filter { $0 <= 1 && $0 >= 0 }
  }

  /// A parabola through the three best neighbours.
  public var best: Float? {
    let s = usable.sorted { $0.position < $1.position }
    guard let i = s.indices.min(by: { s[$0].hfr < s[$1].hfr }) else { return nil }
    guard i > 0, i < s.count - 1 else { return s[i].position }
    let (a, b, c) = (s[i - 1], s[i], s[i + 1])
    let d1 = Double(b.position - a.position), d2 = Double(b.position - c.position)
    let f1 = Double(b.hfr - c.hfr), f2 = Double(b.hfr - a.hfr)
    let den = d1 * f1 - d2 * f2
    guard abs(den) > 1e-12 else { return b.position }
    let x = Double(b.position) - 0.5 * (d1 * d1 * f1 - d2 * d2 * f2) / den
    return Float(min(max(x, Double(a.position)), Double(c.position)))
  }
}
