import XCTest
@testable import StarCore

final class FileTests: XCTestCase {
  func testTIFFLayout() {
    let t = [UInt8](TIFF.encode16(width: 3, height: 2, rgb: (0..<18).map { UInt16($0 * 1000) }, description: "abc", profile: Data([1, 2, 3, 4, 5])))
    XCTAssertEqual(Array(t[0..<4]), [0x49, 0x49, 42, 0])
    let dir = Int(t[4]) | Int(t[5]) << 8
    XCTAssertEqual(dir, 8 + 36)
    let n = Int(t[dir])
    var last = 0
    for k in 0..<n {
      let e = dir + 2 + k * 12, tag = Int(t[e]) | Int(t[e + 1]) << 8
      XCTAssertGreaterThan(tag, last, "tags must be sorted")
      last = tag
      if tag == 34675 {
        let o = Int(t[e + 8]) | Int(t[e + 9]) << 8
        XCTAssertEqual(Array(t[o..<(o + 5)]), [1, 2, 3, 4, 5])
      }
    }
    XCTAssertEqual(Int(t[10]) | Int(t[11]) << 8, 1000)
  }

  func testFITSLayout() {
    let f = FITS.encode(width: 4, height: 2, planes: [[1, 2, 3, 4, 5, 6, 7, 8]], cards: [("OBJECT", FITS.text("sky"))])
    XCTAssertEqual(f.count % 2880, 0)
    XCTAssertEqual(String(decoding: f[0..<30], as: UTF8.self), "SIMPLE  =                    T")
    // The lowest row comes first, big-endian.
    XCTAssertEqual(Array(f[2880..<2884]), [0x40, 0xA0, 0, 0])
  }

  /// A DNG file reduced to the tags that matter, in a sub-directory as cameras write them.
  func testReadsDNG() {
    var d = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
    func u16(_ v: Int) { d.append(contentsOf: [UInt8(v & 255), UInt8(v >> 8 & 255)]) }
    func u32(_ v: Int) { u16(v & 65535); u16(v >> 16 & 65535) }
    // IFD0: neutral and a pointer to the raw directory.
    u16(2)
    u16(330); u16(4); u32(1); u32(100)
    u16(50728); u16(5); u32(3); u32(60)
    u32(0)
    d.append(Data(count: 60 - d.count))
    for (a, b) in [(1, 2), (1, 1), (5, 8)] { u32(a); u32(b) }
    d.append(Data(count: 100 - d.count))
    u16(2)
    u16(50714); u16(3); u32(1); u16(528); u16(0)
    u16(50717); u16(3); u32(1); u16(4095); u16(0)
    u32(0)
    let i = DNGInfo(d)!
    XCTAssertEqual(i.black, [528])
    XCTAssertEqual(i.white, 4095)
    XCTAssertEqual(i.neutral, [0.5, 1, 0.625])
    XCTAssertEqual(i.gains.x, 2)
    XCTAssertEqual(i.gains.z, 1.6, accuracy: 1e-5)
    XCTAssertNil(DNGInfo(Data([1, 2, 3])))
  }

  func testColourMatrixKeepsGrey() {
    var i = DNGInfo()
    i.colorMatrix = [0.9, -0.3, -0.1, -0.4, 1.2, 0.2, -0.1, 0.2, 0.6]
    let m = i.cameraToSRGB
    for r in 0..<3 { XCTAssertEqual(m[r * 3] + m[r * 3 + 1] + m[r * 3 + 2], 1, accuracy: 1e-4) }
  }

  func testFocusSweepFindsTheLowestPoint() {
    var s = FocusSweep()
    for p in FocusSweep.coarse { s.add(.init(position: p, hfr: 1 + 60 * (p - 0.87) * (p - 0.87), count: 100)) }
    for p in s.fine { s.add(.init(position: p, hfr: 1 + 60 * (p - 0.87) * (p - 0.87), count: 100)) }
    // Quite out of focus only a few blobs are left, which must not win.
    s.add(.init(position: 0.5, hfr: 0.5, count: 2))
    XCTAssertEqual(s.best!, 0.87, accuracy: 0.002)
  }

  func testExposureAdvice() {
    XCTAssertEqual(ExposureMath.suggestedISO(background: 0.12, iso: 3200, range: 50...12000), 1600)
    XCTAssertEqual(ExposureMath.suggestedISO(background: 0.001, iso: 3200, range: 50...12000), 6400)
    XCTAssertEqual(ExposureMath.gain(frames: 64), 3, accuracy: 1e-9)
    XCTAssertEqual(ExposureMath.longestWithoutTrail(focal: 2800), 7.3, accuracy: 0.1)
  }
}
