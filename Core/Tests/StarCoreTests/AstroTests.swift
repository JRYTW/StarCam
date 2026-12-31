import XCTest
@testable import StarCore

final class AstroTests: XCTestCase {
  func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

  func testSiderealTime() {
    // Meeus, example 12.b: 1987 April 10, 19:21:00 UT.
    XCTAssertEqual(Astro.siderealTime(date("1987-04-10T19:21:00Z")), 128.7378734, accuracy: 0.001)
  }

  func testMoon() {
    // Meeus, example 47.a: 1992 April 12, 0h TD.
    let m = Astro.moon(date("1992-04-12T00:00:00Z"))
    XCTAssertEqual(m.ra, 134.688, accuracy: 0.5)
    XCTAssertEqual(m.dec, 13.768, accuracy: 0.5)
  }

  func testSun() {
    // Meeus, example 25.a: 1992 October 13, 0h TD.
    let s = Astro.sun(date("1992-10-13T00:00:00Z"))
    XCTAssertEqual(s.ra, 198.38, accuracy: 0.05)
    XCTAssertEqual(s.dec, -7.785, accuracy: 0.05)
  }

  func testGalacticCentre() {
    XCTAssertEqual(Astro.galacticCenter.ra, 266.405, accuracy: 0.01)
    XCTAssertEqual(Astro.galacticCenter.dec, -28.936, accuracy: 0.01)
  }

  func testPolarisStandsAtTheLatitude() {
    let h = Astro.horizontal(.init(ra: 37.95, dec: 89.26), at: .init(latitude: 23.5, longitude: 121), date("2027-01-01T12:00:00Z"))
    XCTAssertEqual(h.altitude, 23.5, accuracy: 0.8)
    XCTAssertTrue(h.azimuth < 1.5 || h.azimuth > 358.5)
  }

  func testMoonPhases() {
    XCTAssertGreaterThan(Astro.moonPhase(date("2024-04-23T23:49:00Z")).light, 0.995)
    XCTAssertLessThan(Astro.moonPhase(date("2024-04-08T18:21:00Z")).light, 0.005)
  }

  func testSummerNightInTaiwan() {
    // New moon on 2026-06-15; from Hehuanshan the centre of the Milky Way stands in the south around midnight, 90 - 24.1 - 28.9 = 37° high.
    let p = NightPlan(date: date("2026-06-15T14:00:00Z"), place: .init(latitude: 24.14, longitude: 121.27))
    XCTAssertEqual(p.best!.center, 36.9, accuracy: 0.6)
    XCTAssertEqual(p.best!.centerAzimuth, 180, accuracy: 3)
    XCTAssertEqual(p.best!.time.timeIntervalSince(date("2026-06-15T16:10:00Z")), 0, accuracy: 1200)
    XCTAssertGreaterThan(p.milkyWay!.duration, 5 * 3600)
  }

  func testNoMilkyWayCentreInJanuaryEvenings() {
    let p = NightPlan(date: date("2027-01-01T12:00:00Z"), place: .init(latitude: 24.14, longitude: 121.27))
    XCTAssertNotNil(p.dark)
    XCTAssertNil(p.milkyWay)
  }

  func testProjection() {
    // Upright phone that looks north: x is east, y up, and the screen looks south.
    let p = SkyProjector(worldToDevice: [0, -1, 0, 0, 0, 1, -1, 0, 0], focal: 1000)
    XCTAssertEqual(p.aim.azimuth.truncatingRemainder(dividingBy: 360), 0, accuracy: 1e-6)
    XCTAssertEqual(p.aim.altitude, 0, accuracy: 1e-6)
    let e = p.project(.init(azimuth: 10, altitude: 0))!
    XCTAssertEqual(e.x, 176.3, accuracy: 0.1)
    XCTAssertLessThan(p.project(.init(azimuth: 0, altitude: 10))!.y, -170)
    XCTAssertNil(p.project(.init(azimuth: 180, altitude: 0)))
  }
}
