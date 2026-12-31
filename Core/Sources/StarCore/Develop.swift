import Foundation

/// All that can be set in the editor. Everything works on the linear stack, so nothing is lost by changing it.
public struct Look: Codable, Equatable {
  public enum Curve: Int, Codable { case night = 0, day = 1 }

  public var curve: Curve = .night
  /// In stops.
  public var exposure: Float = 0
  public var black: Float = 0
  public var white: Float = 1
  /// Midtone balance: the smaller, the stronger faint light is lifted.
  public var midtone: Float = 0.5
  /// Share of the light pollution that is taken away.
  public var gradient: Float = 0.85
  public var vignette: Float = 0
  public var temperature: Float = 0
  public var tint: Float = 0
  public var saturation: Float = 1.25
  public var contrast: Float = 0.15
  /// Large shapes: the band of the Milky Way with its dark clouds.
  public var structure: Float = 0.5
  public var clarity: Float = 0.2
  public var sharpen: Float = 0.2
  public var denoise: Float = 0.6
  public var colorDenoise: Float = 0.7
  public var starReduction: Float = 0
  /// Ground, in stops.
  public var ground: Float = 0
  public var trails: Float = 1

  public init() {}

  public static var day: Look {
    var l = Look()
    l.curve = .day
    l.gradient = 0
    l.saturation = 1
    l.contrast = 0
    l.structure = 0
    l.clarity = 0
    l.sharpen = 0
    l.denoise = 0
    l.colorDenoise = 0
    return l
  }

  /// Multipliers for red, green and blue.
  public var balance: SIMD3<Float> {
    let r = pow(2, 0.5 * temperature + 0.25 * tint), g = pow(2, -0.35 * tint), b = pow(2, -0.5 * temperature + 0.25 * tint)
    return SIMD3(r, g, b)
  }
}

/// A smooth surface per colour: brightness = Σ c · (1, x, y, x², xy, y²), with x and y from the centre in half long sides.
public struct Gradient: Codable, Equatable {
  public var terms: [SIMD3<Float>]
  /// The level that the sky keeps, the same for all colours, so that it turns neutral.
  public var pedestal: Float

  public static let none = Gradient(terms: Array(repeating: .zero, count: 6), pedestal: 0)

  @inlinable public static func basis(_ x: Float, _ y: Float) -> [Float] { [1, x, y, x * x, x * y, y * y] }

  @inlinable public func value(_ x: Float, _ y: Float) -> SIMD3<Float> {
    let b = Self.basis(x, y)
    var s = SIMD3<Float>.zero
    for i in 0..<6 { s += terms[i] * b[i] }
    return s
  }

  /// The same for a whole stack, from a small copy of it.
  public static func fit(_ s: StackResult, look: Look) -> Gradient {
    guard let base = s.sky ?? s.ground else { return .none }
    let factor = max(1, base.mean.width / 168)
    var small = base.mean.binned(factor), weight = base.weight.binned(factor)
    let most = max(weight.data.max() ?? 1, 1e-6)
    let half = Float(max(small.width, small.height)) / 2, w = small.width, h = small.height
    let corner = Float(w * w + h * h) / 4 / (half * half)
    for y in 0..<h {
      for x in 0..<w {
        let i = y * w + x, u = (Float(x) - Float(w - 1) / 2) / half, v = (Float(y) - Float(h - 1) / 2) / half
        weight.data[i] /= most
        let flat = 1 + (s.isFlat ? 0 : look.vignette) * (u * u + v * v) / corner
        small.r.data[i] *= flat
        small.g.data[i] *= flat
        small.b.data[i] *= flat
      }
    }
    return fit(small, mask: s.mask, coverage: weight)
  }

  /// Fits the darker part of the sky. Only a second-order surface: it follows the glow of a town, but not the Milky Way.
  public static func fit(_ image: RGBImage, mask: Plane? = nil, coverage: Plane? = nil) -> Gradient {
    let w = image.width, h = image.height, half = Float(max(w, h)) / 2
    var points: [(basis: [Float], c: SIMD3<Float>)] = []
    for y in 0..<h {
      for x in 0..<w {
        if let mask, Resample.mask(mask, Float(x), Float(y), w, h) < 0.98 { continue }
        if let coverage, coverage[x, y] < 0.5 { continue }
        points.append((basis((Float(x) - Float(w - 1) / 2) / half, (Float(y) - Float(h - 1) / 2) / half),
                       SIMD3(image.r[x, y], image.g[x, y], image.b[x, y])))
      }
    }
    guard points.count > 200 else { return .none }
    var terms = Array(repeating: SIMD3<Float>.zero, count: 6)
    for ch in 0..<3 {
      var keep = [Bool](repeating: true, count: points.count)
      var coefficients = [Double](repeating: 0, count: 6)
      for _ in 0..<6 {
        var ata = [Double](repeating: 0, count: 36), atb = [Double](repeating: 0, count: 6)
        for (k, p) in points.enumerated() where keep[k] {
          for i in 0..<6 {
            for j in 0..<6 { ata[i * 6 + j] += Double(p.basis[i] * p.basis[j]) }
            atb[i] += Double(p.basis[i] * p.c[ch])
          }
        }
        for i in 0..<6 { ata[i * 7] += 1e-6 * Double(points.count) }
        guard let c = solveLinear(ata, atb) else { break }
        coefficients = c
        let rest = points.map { p -> Float in
          var model = 0.0
          for i in 0..<6 { model += c[i] * Double(p.basis[i]) }
          return p.c[ch] - Float(model)
        }
        let s = Stats.robust(rest)
        for k in rest.indices { keep[k] = rest[k] < s.median + 1.2 * s.sigma && rest[k] > s.median - 3 * s.sigma }
      }
      for i in 0..<6 { terms[i][ch] = Float(coefficients[i]) }
    }
    var g = Gradient(terms: terms, pedestal: 0)
    g.pedestal = max(0, Stats.percentile(points.map { p in
      let v = g.value(p.basis[1], p.basis[2])
      return 0.25 * v.x + 0.5 * v.y + 0.25 * v.z
    }, 0.05))
    return g
  }
}

/// Everything that a capture leaves behind, in linear light.
public struct StackResult {
  public var sky: MeanStack?
  public var ground: MeanStack?
  public var trails: RGBImage?
  public var mask: Plane?
  /// The corners have been brightened already.
  public var isFlat: Bool
  public init(sky: MeanStack? = nil, ground: MeanStack? = nil, trails: RGBImage? = nil, mask: Plane? = nil, isFlat: Bool = false) {
    self.isFlat = isFlat
    self.sky = sky
    self.ground = ground
    self.trails = trails
    self.mask = mask
  }
}

/// The processor's version of the shaders `compose`, `stretch` and `wavelet`.
public enum Developer {
  public static let identityMatrix: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]

  /// Joins the layers, takes away the light pollution and converts the colours. Still linear.
  public static func compose(_ s: StackResult, look: Look, gradient: Gradient, matrix m: [Float] = identityMatrix) -> RGBImage {
    let base = (s.sky ?? s.ground)!
    let w = base.mean.width, h = base.mean.height, half = Float(max(w, h)) / 2
    let corner = (Float(w * w + h * h) / 4) / (half * half)
    var out = RGBImage(width: w, height: h)
    let gain = look.balance * pow(2, look.exposure)
    let groundGain = pow(2, look.ground)
    let full = s.sky.map { Stats.percentile(stride(from: 0, to: $0.weight.data.count, by: 11).map { i in s.sky!.weight.data[i] }, 0.98) } ?? 1
    for y in 0..<h {
      for x in 0..<w {
        let i = y * w + x
        let u = (Float(x) - Float(w - 1) / 2) / half, v = (Float(y) - Float(h - 1) / 2) / half
        let flat = 1 + (s.isFlat ? 0 : look.vignette) * (u * u + v * v) / corner
        let glow = look.gradient * (gradient.value(u, v) - SIMD3(repeating: gradient.pedestal))
        func pixel(_ p: RGBImage) -> SIMD3<Float> { SIMD3(p.r.data[i], p.g.data[i], p.b.data[i]) * flat }
        var c = SIMD3<Float>.zero
        let share = s.mask.map { Resample.mask($0, Float(x), Float(y), w, h) } ?? 1
        if let ground = s.ground {
          c = pixel(ground.mean)
          // Hardly any colour can be told in the dark; what there is, is mostly noise.
          if s.mask != nil { c += (SIMD3(repeating: 0.25 * c.x + 0.5 * c.y + 0.25 * c.z) - c) * (0.7 * (1 - share)) }
          c = c * (s.mask == nil ? 1 : groundGain + (1 - groundGain) * share) - glow * share
        }
        if let sky = s.sky {
          let covered = s.ground == nil ? 1 : share * Horizon.smoothstep(0.02, 0.2, sky.weight.data[i] / full)
          c = c * (1 - covered) + (pixel(sky.mean) - glow) * covered
        }
        if let trails = s.trails {
          let d = pixel(trails) - glow * share - c
          let l = 0.25 * d.x + 0.5 * d.y + 0.25 * d.z
          // The brightest of many frames is always a little brighter than their mean, by noise alone.
          let noise = max(s.ground?.variance.data[i] ?? 0, 1e-10).squareRoot()
          c += d * (Horizon.smoothstep(4.5, 9, l / noise) * look.trails)
        }
        c *= gain
        out.r.data[i] = m[0] * c.x + m[1] * c.y + m[2] * c.z
        out.g.data[i] = m[3] * c.x + m[4] * c.y + m[5] * c.z
        out.b.data[i] = m[6] * c.x + m[7] * c.y + m[8] * c.z
      }
    }
    return out
  }

  /// Chooses black, white and midtone so that the sky becomes dark grey and faint light stands out from it.
  public static func autoStretch(_ linear: RGBImage, mask: Plane? = nil, target: Float = 0.17, look: Look) -> Look {
    var look = look
    var v: [Float] = [], below: [Float] = []
    for y in 0..<linear.height {
      for x in 0..<linear.width {
        let i = y * linear.width + x
        let share = mask.map { Resample.mask($0, Float(x), Float(y), linear.width, linear.height) } ?? 1
        let l = luma(SIMD3(linear.r.data[i], linear.g.data[i], linear.b.data[i]))
        // Exactly nothing is the empty paper around a panorama.
        if l == 0 { continue }
        if share > 0.9 { v.append(l) } else if share < 0.1 { below.append(l) }
      }
    }
    guard v.count > 50 else { return look }
    if look.curve == .day {
      look.exposure += log2(0.75 / max(Stats.percentile(v, 0.99), 1e-4))
      return look
    }
    let s = Stats.robust(v)
    let sigma = max(s.sigma, 1e-6)
    look.black = s.median - 2.6 * sigma
    look.white = max(Stats.percentile(v, 0.9995), s.median + 25 * sigma)
    // The ground is lifted until it is a dark shape with something in it.
    if below.count > 50 {
      let level = max(Stats.median(below), 1e-6) / pow(2, look.ground)
      let wish = look.black + 0.45 * (s.median - look.black)
      look.ground = max(0, min(1.5, log2(max(wish, 1e-6) / level)))
    }
    look.midtone = mtf(target, (s.median - look.black) / (look.white - look.black))
    return look
  }

  @inlinable public static func luma(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

  /// Midtone transfer function: 0 → 0, m → 0.5, 1 → 1.
  @inlinable public static func mtf(_ m: Float, _ x: Float) -> Float {
    // Below black it goes on as a straight line: cutting there would turn noise into light, and into a cast of colour.
    if x <= 0 { return x * (1 - m) / m }
    if x >= 1 { return 1 }
    return (m - 1) * x / ((2 * m - 1) * x - m)
  }

  static func srgb(_ v: Float) -> Float {
    let v = min(max(v, 0), 1)
    return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
  }

  /// Linear light so that black is 0 and white is 1.
  @inlinable public static func normalize(_ c: SIMD3<Float>, _ look: Look) -> SIMD3<Float> {
    look.curve == .day ? c : (c - SIMD3(repeating: look.black)) / (look.white - look.black)
  }

  /// From normalized linear light to what the screen shows.
  public static func stretch(_ c: SIMD3<Float>, _ look: Look) -> SIMD3<Float> {
    if look.curve == .day { return SIMD3(srgb(c.x), srgb(c.y), srgb(c.z)) }
    let l = luma(c)
    let y = mtf(look.midtone, l)
    // Lifting the brightness alone keeps the colours of the stars; lifting each colour keeps their cores from burning out.
    let kept = l > 1e-4 ? c * (y / l) : c * ((1 - look.midtone) / look.midtone)
    let each = SIMD3(mtf(look.midtone, c.x), mtf(look.midtone, c.y), mtf(look.midtone, c.z))
    let mixed = kept * 0.6 + each * 0.4
    return SIMD3(min(mixed.x, 1), min(mixed.y, 1), min(mixed.z, 1))
  }

  public static let scales = 8

  /// The picture goes through the scales twice: in linear light to take the noise out, while it is still the same on both sides
  /// of the truth, and after the stretch to bring out the structure.
  public enum Pass { case denoise, structure }

  /// What each scale of the picture is multiplied with. Scale k holds details of about 2^k pixels.
  public static func scaleGain(_ look: Look, _ k: Int) -> Float {
    switch k {
    case 0, 1: return look.sharpen * (k == 0 ? 0.6 : 1)
    case 2: return look.sharpen * 0.4
    case 3, 4: return look.clarity
    case 5: return 0.5 * (look.clarity + look.structure)
    default: return look.structure * 1.6
    }
  }

  /// How far noise reaches in each scale, measured in the noise of the finest one. The finest gets a margin: with millions of
  /// pixels, many are far off by chance, and no star is that small.
  public static let noiseShare: [Float] = [1.5, 0.75, 0.36, 0.18, 0.09, 0.045, 0, 0]

  /// Share of a detail of the size `v` that stays, if noise reaches up to `t`. What is clearly more than noise stays as it is;
  /// shrinking that as well would draw rings round bright stars. A trace of the grain stays: without it the sky looks painted.
  @usableFromInline static func keep(_ v: Float, _ t: Float) -> Float { t <= 0 ? 1 : min(max((v - t) / t, 0.1), 1) }

  /// `noise` is the strength of the finest scale here, of brightness (x) and of colour (y); see `NoiseMap`.
  @usableFromInline static func shape(_ d: SIMD3<Float>, _ k: Int, _ look: Look, _ noise: SIMD3<Float>, _ pass: Pass) -> SIMD3<Float> {
    var l = luma(d)
    var color = d - SIMD3(repeating: l)
    if pass == .structure {
      if k < 3, l > 0 { l *= 1 - 0.75 * look.starReduction }
      // Strong edges get less: a boost in proportion would put dark rings round bright stars.
      l *= 1 + scaleGain(look, k) / (1 + abs(l) / 0.06)
      return color + SIMD3(repeating: l)
    }
    let t = 4 * look.denoise * noise.x * noiseShare[k]
    l *= keep(abs(l), t)
    if k < 6 {
      let size = max(abs(color.x), max(abs(color.y), abs(color.z)))
      let c = (k < 2 ? 6 : 10) * look.colorDenoise * noise.y * noiseShare[k]
      color *= keep(size, c)
    }
    return color + SIMD3(repeating: l)
  }

  /// Up to which brightness a place belongs to the sky; what is above is a star. Stars are set aside while the scales are
  /// worked on: they are thousands of times brighter than the noise, and any change of their scales shows as rings round them.
  @usableFromInline static func starLimit(_ look: Look, _ noise: SIMD3<Float>, _ pass: Pass) -> Float {
    if look.curve == .day { return .infinity }
    if pass == .denoise { return noise.z + 20 * noise.x + 0.25 * abs(noise.z) }
    return stretch(SIMD3(repeating: noise.z), look).x + 0.12
  }

  /// The sky without the top of the stars.
  @usableFromInline static func below(_ c: SIMD3<Float>, _ limit: Float) -> SIMD3<Float> {
    // The strongest colour counts: a blue star is hardly brighter than the sky, and yet far bluer.
    let l = max(c.x, max(c.y, c.z))
    return l > limit && l > 0 ? c * max(0, limit / l) : c
  }

  /// Splits the picture into scales and puts it together again: noise out, structure up. `first` is the scale of one pixel.
  public static func wavelets(_ image: [SIMD3<Float>], width w: Int, height h: Int, look: Look, noise: NoiseMap, pass: Pass, first: Int = 0) -> [SIMD3<Float>] {
    var current = image
    for y in 0..<h { for x in 0..<w { current[y * w + x] = below(image[y * w + x], starLimit(look, noise.at(x, y), pass)) } }
    let top = pass == .structure ? 1 - 0.75 * look.starReduction : 1
    let stars = image.indices.map { (image[$0] - current[$0]) * top }
    var next = image, tmp = image
    var out = [SIMD3<Float>](repeating: .zero, count: image.count)
    let b: [Float] = [1 / 16, 1 / 4, 3 / 8, 1 / 4, 1 / 16]
    for k in first..<scales {
      let step = 1 << (k - first)
      for y in 0..<h {
        for x in 0..<w {
          var s = SIMD3<Float>.zero
          for i in 0..<5 { s += current[y * w + mirror(x + (i - 2) * step, w)] * b[i] }
          tmp[y * w + x] = s
        }
      }
      for y in 0..<h {
        for x in 0..<w {
          var s = SIMD3<Float>.zero
          for i in 0..<5 { s += tmp[mirror(y + (i - 2) * step, h) * w + x] * b[i] }
          next[y * w + x] = s
        }
      }
      for y in 0..<h { for x in 0..<w { let i = y * w + x; out[i] += shape(current[i] - next[i], k, look, noise.at(x, y), pass) } }
      swap(&current, &next)
    }
    for i in out.indices { out[i] += current[i] + stars[i] }
    return out
  }

  @usableFromInline static func mirror(_ i: Int, _ n: Int) -> Int {
    var i = i
    if i < 0 { i = -i }
    if i >= n { i = 2 * (n - 1) - i }
    return min(max(i, 0), n - 1)
  }

  /// Contrast and colour at the very end.
  public static func finish(_ c: SIMD3<Float>, _ look: Look) -> SIMD3<Float> {
    var l = luma(c)
    let color = (c - SIMD3(repeating: l)) * look.saturation
    let x = min(max(l, 0), 1)
    let curved = x * x * (3 - 2 * x)
    // The middle of the curve sits at the grey of the sky, not at half brightness.
    let t = pow(x, 0.5), night = pow(t * t * (3 - 2 * t), 2)
    l += look.contrast * ((look.curve == .night ? night : curved) - x)
    let o = color + SIMD3(repeating: l)
    return SIMD3(min(max(o.x, 0), 1), min(max(o.y, 0), 1), min(max(o.z, 0), 1))
  }

  /// The whole way from the stack to the finished picture.
  public static func develop(_ s: StackResult, look: Look, gradient: Gradient, matrix: [Float] = identityMatrix) -> (pixels: [SIMD3<Float>], width: Int, height: Int) {
    let linear = compose(s, look: look, gradient: gradient, matrix: matrix)
    let w = linear.width, h = linear.height
    let light = (0..<(w * h)).map { normalize(SIMD3(linear.r.data[$0], linear.g.data[$0], linear.b.data[$0]), look) }
    let noise = NoiseMap(light, width: w, height: h)
    let calm = wavelets(light, width: w, height: h, look: look, noise: noise, pass: .denoise).map { stretch($0, look) }
    return (wavelets(calm, width: w, height: h, look: look, noise: noise, pass: .structure).map { finish($0, look) }, w, h)
  }
}

/// Noise of the finest scale of a picture, measured in tiles. A joined sky is calm where the main lens has looked and
/// grainy outside of it; what is right for one place would be wrong for the other.
public struct NoiseMap {
  public static let tile = 48
  public let columns: Int, rows: Int
  /// Noise of the brightness, noise of the colour and brightness of the sky in turn, and one place that is not used.
  public var values: [Float]

  public init(columns: Int, rows: Int, values: [Float]) {
    self.columns = columns
    self.rows = rows
    self.values = values
  }

  public init(_ image: [SIMD3<Float>], width w: Int, height h: Int) {
    self.init(width: w, height: h) { image[$1 * w + $0] }
  }

  public init(width w: Int, height h: Int, pixel: (Int, Int) -> SIMD3<Float>) {
    columns = max(1, w / Self.tile)
    rows = max(1, h / Self.tile)
    values = []
    for r in 0..<rows {
      for c in 0..<columns {
        var light: [Float] = [], color: [Float] = [], level: [Float] = []
        for y in stride(from: max(1, r * Self.tile), to: min(h - 1, (r + 1) * Self.tile), by: 3) {
          for x in stride(from: max(1, c * Self.tile), to: min(w - 1, (c + 1) * Self.tile), by: 3) {
            let d = pixel(x, y) - (pixel(x - 1, y) + pixel(x + 1, y) + pixel(x, y - 1) + pixel(x, y + 1)) * 0.25
            let l = Developer.luma(d)
            light.append(l)
            level.append(Developer.luma(pixel(x, y)))
            color.append(d.x - l)
            color.append(d.z - l)
          }
        }
        values.append(light.isEmpty ? 0 : Stats.robust(light).sigma * 0.8)
        values.append(color.isEmpty ? 0 : Stats.robust(color).sigma * 0.8)
        values.append(level.isEmpty ? 0 : Stats.median(level))
        values.append(0)
      }
    }
  }

  public func at(_ x: Int, _ y: Int) -> SIMD3<Float> {
    let fx = min(max((Float(x) + 0.5) / Float(Self.tile) - 0.5, 0), Float(columns - 1)), fy = min(max((Float(y) + 0.5) / Float(Self.tile) - 0.5, 0), Float(rows - 1))
    let c = Int(fx), r = Int(fy), c1 = min(c + 1, columns - 1), r1 = min(r + 1, rows - 1), u = fx - Float(c), v = fy - Float(r)
    func one(_ k: Int) -> Float {
      (values[(r * columns + c) * 4 + k] * (1 - u) + values[(r * columns + c1) * 4 + k] * u) * (1 - v)
        + (values[(r1 * columns + c) * 4 + k] * (1 - u) + values[(r1 * columns + c1) * 4 + k] * u) * v
    }
    return SIMD3(one(0), one(1), one(2))
  }
}
