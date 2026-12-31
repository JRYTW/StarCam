import Foundation
import StarCore

enum CaptureMode: String, Codable, CaseIterable, Identifiable {
  case wholeSky, milkyWay, starTrails, meteor, lightTrails, water, manual
  var id: String { rawValue }

  var name: String {
    switch self {
    case .wholeSky: return "整片星空"
    case .milkyWay: return "銀河"
    case .starTrails: return "星軌"
    case .meteor: return "流星"
    case .lightTrails: return "光軌"
    case .water: return "流水"
    case .manual: return "手動"
    }
  }

  var hint: String {
    switch self {
    case .wholeSky: return "手機螢幕朝下平放，自動拍完"
    case .milkyWay: return "腳架固定，星點對齊、地景清晰"
    case .starTrails: return "腳架固定，拍出星星繞行的軌跡"
    case .meteor: return "連續守候，自動挑出流星"
    case .lightTrails: return "車燈、光繪、煙火"
    case .water: return "絲絹流水、雲、讓人潮消失"
    case .manual: return "自己決定每一項"
    }
  }

  /// Raw frames for the stars. Video for everything whose light must not have gaps.
  var usesRAW: Bool { self != .lightTrails && self != .water }
  var isNight: Bool { usesRAW }

  var options: StackOptions {
    switch self {
    case .wholeSky, .milkyWay: return StackOptions(align: true, ground: true)
    case .starTrails: return StackOptions(align: false, trails: true)
    case .meteor: return StackOptions(align: true, ground: true, meteors: true)
    case .lightTrails: return StackOptions(align: false, trails: true, reject: false)
    case .water: return StackOptions(align: false, reject: false)
    case .manual: return StackOptions(align: true, ground: true)
    }
  }
}

/// Everything that can be set before a capture.
struct CaptureSettings: Codable, Equatable {
  var mode = CaptureMode.wholeSky
  var lens = LensKind.wide
  /// Whole length in seconds.
  var length = 600.0
  /// nil: as long as the camera can.
  var shutter: Double?
  /// nil: chosen by the brightness of the sky.
  var iso: Float?
  /// nil: found by the stars.
  var focus: Float?
  var kelvin: Float = 4000
  /// Seconds between the starts of two frames; 0 is one right after the other.
  var interval = 0.0
  var delay = 3.0
  var twoLenses = true
  var startsWhenFlat = true
  var waitsForBestTime = false
  var align = true
  var ground = true
  var reject = true
  /// Comet tails: how much old light stays from frame to frame.
  var tail = 1.0
  var keepsRAW = false
  var makesTimeLapse = false
  var savesToPhotos = true
  var speaks = true
  var redLight = false
  var usesDark = true

  static func load() -> CaptureSettings {
    UserDefaults.standard.data(forKey: "settings").flatMap { try? JSONDecoder().decode(CaptureSettings.self, from: $0) } ?? CaptureSettings()
  }
  func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "settings") }

  var options: StackOptions {
    var o = mode.options
    if mode == .manual { o.align = align }
    if mode == .milkyWay || mode == .manual { o.ground = ground }
    if mode.isNight { o.reject = reject }
    if mode == .starTrails { o.keep = Float(tail) }
    return o
  }
}

/// What is known about a lens from earlier nights: its distortion is the same every time.
enum LensMemory {
  static func load(_ kind: LensKind, _ told: Lens) -> Lens {
    guard let d = UserDefaults.standard.data(forKey: "lens-\(kind.rawValue)"), let l = try? JSONDecoder().decode(Lens.self, from: d),
          l.width == told.width, l.height == told.height, abs(l.focal / told.focal - 1) < 0.06 else { return told }
    return l
  }
  static func save(_ kind: LensKind, _ lens: Lens) { UserDefaults.standard.set(try? JSONEncoder().encode(lens), forKey: "lens-\(kind.rawValue)") }
}
