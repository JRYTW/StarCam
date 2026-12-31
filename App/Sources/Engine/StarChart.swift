import Foundation
import StarCore

/// The finished sky drawn anew: the zenith in the middle, north at the top.
enum StarChart {
  static func make(_ gpu: GPU, _ shot: Shot, _ l: Layers) throws -> Layers? {
    guard let lens = shot.lens, let rotation = shot.rotation, let sky = l.sky else { return nil }
    let small = sky.small(16)
    let panel = MosaicPanel(sky: sky, ground: l.ground, coverage: small.coverage, mask: l.mask, small: small.image, stars: [], lens: lens, attitude: rotation, time: 0)
    let s = Mosaic.Solution(lenses: [lens], rotations: [rotation], joined: [true], error: 0, gains: [1])
    let (w, h) = Mosaic.size(.fisheye, lens, rotation), k = 8, mw = w / k, mh = h / k
    let out = try HalfImage(gpu, width: w, height: h), ground = l.ground == nil ? nil : try HalfImage(gpu, width: w, height: h)
    let sp = out.pixels, gp = ground?.pixels
    var mask = Plane(width: mw, height: mh)
    mask.data.withUnsafeMutableBufferPointer { b in
      let m = b.baseAddress!
      Mosaic.render([panel], s, projection: .fisheye, latitude: nil, vignette: l.isFlat ? 0 : shot.look.vignette) { y, row in
        for x in 0..<w {
          sp[y * w + x] = SIMD4(Float16(row.sky[x * 4]), Float16(row.sky[x * 4 + 1]), Float16(row.sky[x * 4 + 2]), Float16(row.sky[x * 4 + 3]))
          gp?[y * w + x] = SIMD4(Float16(row.ground[x * 4]), Float16(row.ground[x * 4 + 1]), Float16(row.ground[x * 4 + 2]), Float16(row.ground[x * 4 + 3]))
        }
        if y % k == k / 2, y / k < mh { for x in 0..<mw { m[(y / k) * mw + x] = row.mask[x * k + k / 2] } }
      }
    }
    return Layers(width: w, height: h, sky: out, ground: ground, trails: nil, mask: ground == nil ? nil : mask, noise: l.noise, isFlat: true)
  }
}
