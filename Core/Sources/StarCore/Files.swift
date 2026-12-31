import Foundation

public enum FITS {
  /// 32-bit float FITS with three planes, for Siril, PixInsight and other programs for astronomers.
  public static func encode(width: Int, height: Int, planes: [[Float]], cards: [(String, String)] = []) -> Data {
    var header = ""
    func card(_ k: String, _ v: String) {
      header += (k.padding(toLength: 8, withPad: " ", startingAt: 0) + "= " + v).padding(toLength: 80, withPad: " ", startingAt: 0)
    }
    func number(_ v: Int) -> String { String(repeating: " ", count: max(0, 20 - String(v).count)) + String(v) }
    card("SIMPLE", String(repeating: " ", count: 19) + "T")
    card("BITPIX", number(-32))
    card("NAXIS", number(planes.count > 1 ? 3 : 2))
    card("NAXIS1", number(width))
    card("NAXIS2", number(height))
    if planes.count > 1 { card("NAXIS3", number(planes.count)) }
    for (k, v) in cards { card(k, v) }
    header += "END".padding(toLength: 80, withPad: " ", startingAt: 0)
    header = header.padding(toLength: (header.count + 2879) / 2880 * 2880, withPad: " ", startingAt: 0)
    var out = Data(header.utf8)
    for p in planes {
      // The first row of a FITS picture is the lowest one.
      for y in stride(from: height - 1, through: 0, by: -1) {
        let row = (0..<width).map { p[y * width + $0].bitPattern.bigEndian }
        row.withUnsafeBytes { out.append(contentsOf: $0) }
      }
    }
    out.append(Data(count: (2880 - out.count % 2880) % 2880))
    return out
  }

  public static func text(_ s: String) -> String { "'" + s.filter { $0.isASCII && $0 != "'" }.prefix(66).padding(toLength: 8, withPad: " ", startingAt: 0) + "'" }
}

public enum TIFF {
  /// Uncompressed 16-bit RGB. `rgb` holds three values per pixel; `profile` is an ICC profile.
  public static func encode16(width: Int, height: Int, rgb: [UInt16], description: String = "", profile: Data? = nil) -> Data {
    precondition(rgb.count == width * height * 3)
    var entries: [(UInt16, UInt16, Int, Data)] = []
    func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
    func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
    let bytes = rgb.count * 2
    entries.append((256, 4, 1, le32(width)))
    entries.append((257, 4, 1, le32(height)))
    entries.append((258, 3, 3, le16(16) + le16(16) + le16(16)))
    entries.append((259, 3, 1, le16(1)))
    entries.append((262, 3, 1, le16(2)))
    if !description.isEmpty { let d = Data(description.utf8) + Data([0]); entries.append((270, 2, d.count, d)) }
    entries.append((273, 4, 1, le32(8)))
    entries.append((277, 3, 1, le16(3)))
    entries.append((278, 4, 1, le32(height)))
    entries.append((279, 4, 1, le32(bytes)))
    entries.append((282, 5, 1, le32(300) + le32(1)))
    entries.append((283, 5, 1, le32(300) + le32(1)))
    entries.append((284, 3, 1, le16(1)))
    entries.append((296, 3, 1, le16(2)))
    if let profile { entries.append((34675, 7, profile.count, profile)) }

    let directory = 8 + bytes
    var out = Data([0x49, 0x49, 42, 0]) + le32(directory)
    out.reserveCapacity(directory + 4096)
    rgb.withUnsafeBytes { out.append(contentsOf: $0) }
    var extra = Data()
    let extraStart = directory + 2 + entries.count * 12 + 4
    out += le16(entries.count)
    for (tag, type, count, value) in entries {
      out += le16(Int(tag)) + le16(Int(type)) + le32(count)
      if value.count <= 4 {
        out += value + Data(count: 4 - value.count)
      } else {
        out += le32(extraStart + extra.count)
        extra += value
        if extra.count % 2 == 1 { extra.append(0) }
      }
    }
    out += le32(0) + extra
    return out
  }
}

/// The few values of a DNG file without which its numbers mean nothing.
public struct DNGInfo: Equatable, Codable {
  public var black: [Double] = []
  public var white: Double?
  /// The colour of grey as the sensor sees it.
  public var neutral: [Double] = []
  /// XYZ to camera, for daylight if there is a choice.
  public var colorMatrix: [Double] = []

  public init() {}

  public init?(_ data: Data) {
    let d = [UInt8](data)
    guard d.count > 16 else { return nil }
    let little = d[0] == 0x49 && d[1] == 0x49
    guard little || (d[0] == 0x4D && d[1] == 0x4D) else { return nil }
    func u16(_ o: Int) -> Int { guard o >= 0, o + 2 <= d.count else { return 0 }; return little ? Int(d[o]) | Int(d[o + 1]) << 8 : Int(d[o]) << 8 | Int(d[o + 1]) }
    func u32(_ o: Int) -> Int { little ? u16(o) | u16(o + 2) << 16 : u16(o) << 16 | u16(o + 2) }
    guard u16(2) == 42 else { return nil }
    let sizes = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4]
    var tags: [Int: [Double]] = [:]
    var queue = [u32(4)], visited = Set<Int>()
    while let at = queue.popLast(), visited.count < 16 {
      guard at > 0, at + 2 <= d.count, visited.insert(at).inserted else { continue }
      let n = u16(at)
      for k in 0..<n {
        let e = at + 2 + k * 12
        guard e + 12 <= d.count else { break }
        let tag = u16(e), type = u16(e + 2), count = u32(e + 4)
        guard type < sizes.count, type > 0, count > 0, count < 4096 else { continue }
        let size = sizes[type] * count, start = size <= 4 ? e + 8 : u32(e + 8)
        guard start + size <= d.count else { continue }
        guard [330, 50714, 50717, 50721, 50722, 50728, 50778, 50779].contains(tag) else { continue }
        let values = (0..<count).map { i -> Double in
          let o = start + i * sizes[type]
          switch type {
          case 1, 7: return Double(d[o])
          case 3: return Double(u16(o))
          case 4, 13: return Double(u32(o))
          case 5: return Double(u32(o)) / Double(max(1, u32(o + 4)))
          case 8: return Double(Int16(truncatingIfNeeded: u16(o)))
          case 9: return Double(Int32(truncatingIfNeeded: u32(o)))
          case 10:
            let q = Int32(truncatingIfNeeded: u32(o + 4))
            return Double(Int32(truncatingIfNeeded: u32(o))) / Double(q == 0 ? 1 : q)
          default: return 0
          }
        }
        if tag == 330 { queue += values.map { Int($0) } } else { tags[tag] = values }
      }
    }
    black = tags[50714] ?? []
    white = tags[50717]?.first
    neutral = tags[50728] ?? []
    // 21 is D65.
    let one = tags[50721] ?? [], two = tags[50722] ?? []
    colorMatrix = (tags[50779]?.first == 21 && two.count == 9) || one.count != 9 ? two : one
    guard white != nil || !black.isEmpty else { return nil }
  }

  /// From white-balanced camera colours to linear sRGB, so that grey stays grey.
  public var cameraToSRGB: [Float] {
    guard colorMatrix.count == 9 else { return Developer.identityMatrix }
    let xyz = [0.4124564, 0.3575761, 0.1804375, 0.2126729, 0.7151522, 0.0721750, 0.0193339, 0.1191920, 0.9503041]
    var m = Matrix3.multiply(colorMatrix, xyz)
    for r in 0..<3 {
      let s = m[r * 3] + m[r * 3 + 1] + m[r * 3 + 2]
      guard abs(s) > 1e-6 else { return Developer.identityMatrix }
      for c in 0..<3 { m[r * 3 + c] /= s }
    }
    return Matrix3.inverse(m)?.map { Float($0) } ?? Developer.identityMatrix
  }

  /// Multipliers for red, green and blue that make grey grey; green stays as it is.
  public var gains: SIMD3<Float> {
    guard neutral.count == 3, neutral.allSatisfy({ $0 > 0.01 }) else { return SIMD3(2, 1, 1.8) }
    return SIMD3(Float(neutral[1] / neutral[0]), 1, Float(neutral[1] / neutral[2]))
  }
}
