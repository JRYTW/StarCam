import CoreGraphics
import Foundation
import Metal
import StarCore

/// The layers of one picture, as they are kept on disk.
struct Layers {
  var width: Int, height: Int
  var sky: HalfImage?
  var ground: HalfImage?
  var trails: HalfImage?
  var mask: Plane?
  var noise: Float = 0.001
  /// The corners have been brightened already.
  var isFlat = false

  init(_ l: StackLayer) {
    let any = l.sky ?? l.ground!
    self.init(width: any.width, height: any.height, sky: l.sky, ground: l.ground, trails: l.trails, mask: l.ground == nil ? nil : l.mask, noise: l.noise)
  }

  init(width: Int, height: Int, sky: HalfImage?, ground: HalfImage?, trails: HalfImage?, mask: Plane?, noise: Float, isFlat: Bool = false) {
    self.width = width
    self.height = height
    self.sky = sky
    self.ground = ground
    self.trails = trails
    self.mask = mask
    self.noise = noise
    self.isFlat = isFlat
  }

  /// Small copies in the form that StarCore works with.
  func small(_ factor: Int) -> StackResult {
    func stack(_ i: HalfImage) -> MeanStack {
      let s = i.small(factor)
      var m = MeanStack(width: s.image.width, height: s.image.height)
      m.mean = s.image
      m.weight = s.coverage
      for k in m.variance.data.indices { m.variance.data[k] = noise * noise }
      return m
    }
    return StackResult(sky: sky.map(stack), ground: ground.map(stack), trails: trails?.small(factor).image, mask: mask, isFlat: isFlat)
  }
}

final class Renderer {
  private let gpu: GPU
  init(_ gpu: GPU) { self.gpu = gpu }

  /// Light pollution and brightness, chosen by what is in the picture.
  static func automatic(_ layers: Layers, start: Look) -> (Look, Gradient) {
    let s = layers.small(max(4, layers.width / 336))
    guard start.curve == .night else { return (Developer.autoStretch(Developer.compose(s, look: start, gradient: .none), look: start), .none) }
    let g = Gradient.fit(s, look: start)
    return (Developer.autoStretch(Developer.compose(s, look: start, gradient: g), mask: layers.mask, look: start), g)
  }

  private func params(_ l: Layers, _ look: Look, _ g: Gradient, step: Int) -> LookParams {
    let gain = look.balance * pow(2, look.exposure)
    let t = g.terms.map { SIMD4($0, 0) }
    let first = Int(log2(Double(step)).rounded())
    let s = (0..<8).map { k -> SIMD4<Float> in
      // Averaging blocks of pixels has already calmed the picture: its finest scale is what is measured there.
      SIMD4(Developer.scaleGain(look, k), Developer.noiseShare[max(0, k - first)], 0, 0)
    }
    return LookParams(size: SIMD4(UInt32(l.width / step), UInt32(l.height / step), UInt32(step), look.curve == .day ? 1 : 0),
                      layers: SIMD4(l.sky == nil ? 0 : 1, l.ground == nil ? 0 : 1, l.trails == nil ? 0 : 1, l.mask == nil ? 0 : 1),
                      mask: SIMD4(UInt32(l.mask?.width ?? 0), UInt32(l.mask?.height ?? 0), UInt32(l.width), UInt32(l.height)),
                      gain: SIMD4(gain, pow(2, look.ground)),
                      range: SIMD4(look.black, 1 / max(look.white - look.black, 1e-6), min(max(look.midtone, 0.0005), 0.9995), look.saturation),
                      light: SIMD4(look.gradient, g.pedestal, l.isFlat ? 0 : look.vignette, look.trails),
                      extra: SIMD4(l.noise, look.contrast, look.denoise, look.colorDenoise), detail: SIMD4(look.starReduction, 0, 0, 0),
                      scale: (s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]), glow: (t[0], t[1], t[2], t[3], t[4], t[5]))
  }

  /// Four values of 8 or 16 bits per pixel. `step`: how many pixels of the stack make one of the picture; 1, 2, 4 or 8.
  private func develop(_ l: Layers, _ look: Look, _ g: Gradient, step: Int, deep: Bool) throws -> (MTLBuffer, Int, Int) {
    let p = params(l, look, g, step: step), w = l.width / step, h = l.height / step, first = Int(log2(Double(step)).rounded())
    let none = try gpu.buffer(Float.self, 4)
    var a = try gpu.buffer(SIMD4<Float16>.self, w * h), b = try gpu.buffer(SIMD4<Float16>.self, w * h)
    let across = try gpu.buffer(SIMD4<Float16>.self, w * h), sum = try gpu.buffer(SIMD4<Float16>.self, w * h)
    let mask = try l.mask.map { try gpu.buffer($0.data) } ?? none
    try gpu.run { r in
      try r("compose", w, h, .buffer(l.sky?.buffer ?? none), .buffer(l.ground?.buffer ?? none), .buffer(l.trails?.buffer ?? none), .buffer(mask), .buffer(a), .value(p))
    }

    // Noise and brightness of the sky from place to place. Both passes need it: it also tells what is a star.
    let pixels = a.contents().bindMemory(to: SIMD4<Float16>.self, capacity: w * h)
    let map = NoiseMap(width: w, height: h) { x, y in
      let c = SIMD4<Float>(pixels[y * w + x])
      return SIMD3(c.x, c.y, c.z)
    }
    let noise = try gpu.buffer(map.values), tiles = SIMD4(Float(map.columns), Float(map.rows), Float(NoiseMap.tile), 0)
    let stars = try gpu.buffer(SIMD4<Float16>.self, w * h)

    func scales(structure: Bool) throws {
      try gpu.run { r in try r("splitStars", w, h, .buffer(a), .buffer(stars), .value(p), .buffer(noise), .value(tiles), .value(SIMD4<UInt32>(structure ? 1 : 0, 0, 0, 0))) }
      let last = structure ? 7 : 5
      for k in first...max(first, last) {
        let size = SIMD4<UInt32>(UInt32(w), UInt32(h), UInt32(1 << (k - first)), 0)
        try gpu.run { r in
          try r("blur", w, h, .buffer(a), .buffer(across), .value(size))
          try r("blur", w, h, .buffer(across), .buffer(b), .value(SIMD4<UInt32>(size.x, size.y, size.z, 1)))
          try r("addDetail", w, h, .buffer(a), .buffer(b), .buffer(sum), .value(p), .value(SIMD4<UInt32>(UInt32(k), structure ? 1 : 0, k == first ? 1 : 0, k == max(first, last) ? 1 : 0)), .buffer(noise), .value(tiles))
        }
        swap(&a, &b)
      }
      try gpu.run { r in try r("joinStars", w, h, .buffer(sum), .buffer(stars), .value(SIMD4<UInt32>(UInt32(w), UInt32(h), 0, 0))) }
    }

    if look.denoise > 0 || look.colorDenoise > 0 {
      try scales(structure: false)
    } else {
      try copy(a, sum)
    }
    try gpu.run { r in try r("stretchLight", w, h, .buffer(sum), .buffer(a), .value(p)) }
    if look.structure != 0 || look.clarity != 0 || look.sharpen != 0 || look.starReduction != 0 {
      try scales(structure: true)
    } else {
      try copy(a, sum)
    }
    let out = deep ? try gpu.buffer(SIMD4<UInt16>.self, w * h) : try gpu.buffer(SIMD4<UInt8>.self, w * h)
    try gpu.run { r in try r(deep ? "finish16" : "finish8", w, h, .buffer(sum), .buffer(out), .value(p)) }
    return (out, w, h)
  }

  private func copy(_ a: MTLBuffer, _ b: MTLBuffer) throws { memcpy(b.contents(), a.contents(), min(a.length, b.length)) }

  func image(_ l: Layers, _ look: Look, _ g: Gradient, step: Int) throws -> CGImage {
    let (b, w, h) = try develop(l, look, g, step: step, deep: false)
    // The image keeps the buffer alive.
    let provider = CGDataProvider(dataInfo: Unmanaged.passRetained(b as AnyObject).toOpaque(), data: b.contents(), size: w * h * 4) { info, _, _ in
      if let info { Unmanaged<AnyObject>.fromOpaque(info).release() }
    }
    guard let provider, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let i = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { throw EngineError.noMemory }
    return i
  }

  /// Three values of 16 bits per pixel, without the outermost `margin` pixels.
  func deep(_ l: Layers, _ look: Look, _ g: Gradient, margin m: Int) throws -> (rgb: [UInt16], width: Int, height: Int) {
    let (b, w, h) = try develop(l, look, g, step: 1, deep: true)
    let p = b.contents().bindMemory(to: SIMD4<UInt16>.self, capacity: w * h), cw = w - 2 * m, ch = h - 2 * m
    let rgb = [UInt16](unsafeUninitializedCapacity: cw * ch * 3) { out, count in
      var k = 0
      for y in m..<(h - m) {
        for x in m..<(w - m) {
          let c = p[y * w + x]
          out[k] = c.x
          out[k + 1] = c.y
          out[k + 2] = c.z
          k += 3
        }
      }
      count = k
    }
    return (rgb, cw, ch)
  }
}
