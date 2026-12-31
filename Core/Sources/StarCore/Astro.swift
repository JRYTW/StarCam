import Foundation

/// Where things are in the sky. Good to a fraction of a degree, which is more than a compass can do.
public enum Astro {
  public struct Equatorial: Equatable { public var ra: Double, dec: Double; public init(ra: Double, dec: Double) { self.ra = ra; self.dec = dec } }
  /// Azimuth from north over east, both in degrees.
  public struct Horizontal: Equatable { public var azimuth: Double, altitude: Double; public init(azimuth: Double, altitude: Double) { self.azimuth = azimuth; self.altitude = altitude } }
  public struct Place: Codable, Equatable { public var latitude: Double, longitude: Double; public init(latitude: Double, longitude: Double) { self.latitude = latitude; self.longitude = longitude } }

  static let rad = Double.pi / 180
  static func wrap(_ d: Double) -> Double { let r = d.truncatingRemainder(dividingBy: 360); return r < 0 ? r + 360 : r }

  public static func julianDay(_ t: Date) -> Double { t.timeIntervalSince1970 / 86400 + 2440587.5 }

  /// Greenwich mean sidereal time in degrees.
  public static func siderealTime(_ t: Date) -> Double {
    let d = julianDay(t) - 2451545.0, c = d / 36525
    return wrap(280.46061837 + 360.98564736629 * d + 0.000387933 * c * c)
  }

  public static func horizontal(_ e: Equatorial, at p: Place, _ t: Date) -> Horizontal {
    let h = (siderealTime(t) + p.longitude - e.ra) * rad, d = e.dec * rad, l = p.latitude * rad
    let alt = asin(sin(d) * sin(l) + cos(d) * cos(l) * cos(h))
    let az = atan2(-cos(d) * sin(h), sin(d) * cos(l) - cos(d) * cos(h) * sin(l))
    return Horizontal(azimuth: wrap(az / rad), altitude: alt / rad)
  }

  /// Galactic coordinates to right ascension and declination (J2000).
  public static func equatorial(galacticLongitude l: Double, latitude b: Double) -> Equatorial {
    let ap = 192.85948 * rad, dp = 27.12825 * rad, lp = 122.93192 * rad
    let l = l * rad, b = b * rad
    let dec = asin(sin(dp) * sin(b) + cos(dp) * cos(b) * cos(lp - l))
    let ra = atan2(cos(b) * sin(lp - l), cos(dp) * sin(b) - sin(dp) * cos(b) * cos(lp - l)) + ap
    return Equatorial(ra: wrap(ra / rad), dec: dec / rad)
  }

  public static let galacticCenter = equatorial(galacticLongitude: 0, latitude: 0)

  static func fromEcliptic(_ lon: Double, _ lat: Double, _ c: Double) -> Equatorial {
    let e = (23.439291 - 0.0130042 * c) * rad, l = lon * rad, b = lat * rad
    return Equatorial(ra: wrap(atan2(sin(l) * cos(e) - tan(b) * sin(e), cos(l)) / rad), dec: asin(sin(b) * cos(e) + cos(b) * sin(e) * sin(l)) / rad)
  }

  static func sunLongitude(_ c: Double) -> Double {
    let m = (357.52911 + 35999.05029 * c) * rad
    return wrap(280.46646 + 36000.76983 * c + (1.914602 - 0.004817 * c) * sin(m) + 0.019993 * sin(2 * m) + 0.000289 * sin(3 * m))
  }

  public static func sun(_ t: Date) -> Equatorial {
    let c = (julianDay(t) - 2451545) / 36525
    return fromEcliptic(sunLongitude(c), 0, c)
  }

  static func moonEcliptic(_ c: Double) -> (lon: Double, lat: Double) {
    let l = 218.3164477 + 481267.88123421 * c
    let d = (297.8501921 + 445267.1114034 * c) * rad, m = (357.5291092 + 35999.0502909 * c) * rad
    let n = (134.9633964 + 477198.8675055 * c) * rad, f = (93.2720950 + 483202.0175233 * c) * rad
    let a = 6.288774 * sin(n) + 1.274027 * sin(2 * d - n) + 0.658314 * sin(2 * d)
    let b = 0.213618 * sin(2 * n) - 0.185116 * sin(m) - 0.114332 * sin(2 * f)
    let e = 0.058793 * sin(2 * d - 2 * n) + 0.057066 * sin(2 * d - m - n) + 0.053322 * sin(2 * d + n) + 0.045758 * sin(2 * d - m)
    let lat = 5.128122 * sin(f) + 0.280602 * sin(n + f) + 0.277693 * sin(n - f) + 0.173237 * sin(2 * d - f)
    return (wrap(l + a + b + e), lat)
  }

  public static func moon(_ t: Date) -> Equatorial {
    let c = (julianDay(t) - 2451545) / 36525, m = moonEcliptic(c)
    return fromEcliptic(m.lon, m.lat, c)
  }

  /// `age` from 0 (new) over 0.5 (full) to 1; `light` is the lit share of the disc.
  public static func moonPhase(_ t: Date) -> (age: Double, light: Double) {
    let c = (julianDay(t) - 2451545) / 36525
    let d = wrap(moonEcliptic(c).lon - sunLongitude(c))
    return (d / 360, (1 - cos(d * rad)) / 2)
  }
}

/// What the coming night is good for.
public struct NightPlan {
  public struct Sample { public var time: Date, sun: Double, moon: Double, center: Double, centerAzimuth: Double }
  public var samples: [Sample]
  /// The sun is more than 18° below the horizon.
  public var dark: DateInterval?
  /// Dark, no bright moon in the sky, and the centre of the Milky Way at least 10° high.
  public var milkyWay: DateInterval?
  public var best: Sample?
  public var moonLight: Double
  public var moonAge: Double

  /// The night around `date`: from the noon before it to the next one, by local solar time.
  public init(date: Date, place: Astro.Place, step: TimeInterval = 300) {
    let solar = date.timeIntervalSince1970 / 86400 + place.longitude / 360
    let noon = Date(timeIntervalSince1970: ((solar - 0.5).rounded(.down) + 0.5 - place.longitude / 360) * 86400)
    var list: [Sample] = []
    for k in 0...Int(86400 / step) {
      let t = noon.addingTimeInterval(Double(k) * step)
      let c = Astro.horizontal(Astro.galacticCenter, at: place, t)
      list.append(Sample(time: t, sun: Astro.horizontal(Astro.sun(t), at: place, t).altitude,
                         moon: Astro.horizontal(Astro.moon(t), at: place, t).altitude, center: c.altitude, centerAzimuth: c.azimuth))
    }
    samples = list
    let phase = Astro.moonPhase(noon.addingTimeInterval(43200))
    moonLight = phase.light
    moonAge = phase.age
    let light = phase.light
    dark = Self.longest(list) { $0.sun < -18 }
    milkyWay = Self.longest(list) { $0.sun < -18 && $0.center > 10 && ($0.moon < 0 || light < 0.15) }
    if let m = milkyWay { best = list.filter { m.start <= $0.time && $0.time <= m.end }.max { $0.center < $1.center } }
  }

  static func longest(_ s: [Sample], _ ok: (Sample) -> Bool) -> DateInterval? {
    var best: DateInterval?, start: Date?, last: Date?
    for x in s {
      if ok(x) {
        start = start ?? x.time
        last = x.time
        let i = DateInterval(start: start!, end: x.time)
        if i.duration > (best?.duration ?? 0) { best = i }
      } else {
        start = nil
      }
    }
    _ = last
    return best
  }
}

/// Puts directions in the sky on the screen. World axes as in Core Motion: x north, y west, z up.
public struct SkyProjector {
  /// Takes world directions to the axes of the phone (x right, y up, z out of the screen), row by row.
  public var worldToDevice: [Double]
  /// Focal length in points of the screen.
  public var focal: Double

  public init(worldToDevice: [Double], focal: Double) {
    self.worldToDevice = worldToDevice
    self.focal = focal
  }

  public static func direction(_ h: Astro.Horizontal) -> [Double] {
    let a = h.azimuth * .pi / 180, e = h.altitude * .pi / 180
    return [cos(e) * cos(a), -cos(e) * sin(a), sin(e)]
  }

  /// Offset from the centre of the picture, x right and y down, or nil if it is behind the camera.
  public func project(_ h: Astro.Horizontal) -> (x: Double, y: Double)? {
    let d = Matrix3.apply(worldToDevice, Self.direction(h))
    guard d[2] < -0.05 else { return nil }
    return (focal * d[0] / -d[2], -focal * d[1] / -d[2])
  }

  /// Where the camera on the back points to.
  public var aim: Astro.Horizontal {
    let v = [-worldToDevice[6], -worldToDevice[7], -worldToDevice[8]]
    return Astro.Horizontal(azimuth: Astro.wrap(atan2(-v[1], v[0]) / Astro.rad), altitude: asin(max(-1, min(1, v[2]))) / Astro.rad)
  }
}
