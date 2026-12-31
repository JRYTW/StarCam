#if DEBUG
import Foundation
import StarCore

/// A place and an invented picture, so that the pages can be looked at in the simulator, which has neither camera nor sky.
@MainActor
enum Demo {
  static var isOn: Bool { ProcessInfo.processInfo.arguments.contains("-demo") }
  static let place = Astro.Place(latitude: 24.2, longitude: 121.3)

  static func makeShot(_ gpu: GPU) throws {
    guard ShotStore.shared.list().isEmpty else { return }
    let w = 1008, h = 756, sky = try HalfImage(gpu, width: w, height: h), p = sky.pixels
    var random = SystemRandomNumberGenerator()
    for y in 0..<h {
      for x in 0..<w {
        let across = (Float(x) - 0.5 * Float(w)) * 0.8 + (Float(y) - 0.5 * Float(h)) * 0.6, band = exp(-across * across / 16000) * 0.012
        let v = 0.03 + band + Float.random(in: -0.0006...0.0006, using: &random)
        p[y * w + x] = SIMD4(Float16(v * 1.05), Float16(v), Float16(v * 0.98), 1)
      }
    }
    for _ in 0..<900 {
      let x = Int.random(in: 3..<(w - 3), using: &random), y = Int.random(in: 3..<(h - 3), using: &random), flux = pow(Float.random(in: 0.05...1, using: &random), 6) * 0.9 + 0.004
      for j in -2...2 { for i in -2...2 { p[(y + j) * w + x + i] += SIMD4(repeating: Float16(flux * exp(-Float(i * i + j * j) / 1.2))) } }
    }
    let layers = Layers(width: w, height: h, sky: sky, ground: nil, trails: nil, mask: nil, noise: 0.0006, isFlat: true)
    var s = Shot(width: w, height: h, hasSky: true, noise: 0.0006, isFlat: true, frames: 540, seconds: 540, shutter: 1, iso: 3200, lenses: [.ultraWide, .wide])
    s.lens = Lens(horizontalFieldOfView: 106, width: w, height: h)
    s.rotation = .identity
    (s.look, s.gradient) = Renderer.automatic(layers, start: CaptureDirector.nightLook(.wholeSky))
    try ShotStore.shared.save(layers, for: s)
    try Exporter.write(try Renderer(gpu).image(layers, s.look, s.gradient, step: 2), to: ShotStore.shared.thumbnail(s.id), type: .jpeg, up: .top, shot: nil)
    try ShotStore.shared.save(s)
  }
}
#endif
