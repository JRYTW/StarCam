import CoreGraphics
import Foundation
import ImageIO
import Metal
import StarCore
import UIKit

/// What is known about a finished picture. The light itself lies in files next to it.
struct Shot: Codable, Identifiable, Equatable {
  var id = UUID()
  var date = Date()
  var mode = CaptureMode.wholeSky
  var width = 0, height = 0
  var maskWidth = 0, maskHeight = 0
  var hasSky = false, hasGround = false, hasTrails = false
  var noise: Float = 0.001
  var isFlat = false
  var frames = 0
  var seconds = 0.0
  var shutter = 0.0
  var iso: Float = 0
  var lenses: [LensKind] = []
  var margin = 0
  var up = UpDirection.top
  /// For the star chart: how the first lens draws the sky, and where it looked.
  var lens: Lens?
  var rotation: Rotation?
  var look = Look()
  var gradient = Gradient.none
  var meteors: [Streak] = []
  var isDamaged = false
}

final class ShotStore {
  static let shared = ShotStore()
  let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Shots", isDirectory: true)

  func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
  func thumbnail(_ id: UUID) -> URL { folder(id).appendingPathComponent("preview.jpg") }

  func list() -> [Shot] {
    let names = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    return names.compactMap { u in
      (try? Data(contentsOf: u.appendingPathComponent("info.json"))).flatMap { try? JSONDecoder().decode(Shot.self, from: $0) }
    }.sorted { $0.date > $1.date }
  }

  func prepare(_ id: UUID) throws -> URL {
    let f = folder(id)
    try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
    // Half a gigabyte of raw light has no place in a backup.
    var v = URLResourceValues()
    v.isExcludedFromBackup = true
    var u = f
    try? u.setResourceValues(v)
    return f
  }

  func save(_ s: Shot) throws { try JSONEncoder().encode(s).write(to: prepare(s.id).appendingPathComponent("info.json"), options: .atomic) }

  func save(_ l: Layers, for s: Shot) throws {
    let f = try prepare(s.id)
    func put(_ i: HalfImage?, _ name: String) throws {
      guard let i else { return }
      try Data(bytesNoCopy: i.buffer.contents(), count: i.width * i.height * 8, deallocator: .none).write(to: f.appendingPathComponent(name))
    }
    try put(l.sky, "sky.half")
    try put(l.ground, "ground.half")
    try put(l.trails, "trails.half")
    if let m = l.mask { try m.data.withUnsafeBytes { try Data($0).write(to: f.appendingPathComponent("mask.float")) } }
  }

  func load(_ s: Shot, _ gpu: GPU) throws -> Layers {
    let f = folder(s.id)
    func get(_ has: Bool, _ name: String) throws -> HalfImage? {
      guard has else { return nil }
      let i = try HalfImage(gpu, width: s.width, height: s.height)
      let d = try Data(contentsOf: f.appendingPathComponent(name), options: .mappedIfSafe)
      guard d.count == s.width * s.height * 8 else { throw EngineError.damagedFile }
      d.withUnsafeBytes { i.buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: d.count) }
      return i
    }
    var mask: Plane?
    if s.maskWidth > 0 {
      let d = try Data(contentsOf: f.appendingPathComponent("mask.float"))
      guard d.count == s.maskWidth * s.maskHeight * 4 else { throw EngineError.damagedFile }
      mask = Plane(width: s.maskWidth, height: s.maskHeight, data: d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) })
    }
    return Layers(width: s.width, height: s.height, sky: try get(s.hasSky, "sky.half"), ground: try get(s.hasGround, "ground.half"), trails: try get(s.hasTrails, "trails.half"),
                  mask: mask, noise: s.noise, isFlat: s.isFlat)
  }

  func delete(_ id: UUID) { try? FileManager.default.removeItem(at: folder(id)) }

  func size(_ id: UUID) -> Int64 {
    let e = FileManager.default.enumerator(at: folder(id), includingPropertiesForKeys: [.fileSizeKey])
    return (e?.allObjects as? [URL] ?? []).reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
  }

  func files(_ id: UUID, ending: String) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == ending }.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  static var freeSpace: Int64 {
    let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    return (try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? .max
  }
}

/// Dark frames: the lens covered, everything else as for the stars. What is left is the fault of the sensor.
enum DarkLibrary {
  private static var root: URL { ShotStore.shared.root.deletingLastPathComponent().appendingPathComponent("Darks", isDirectory: true) }
  private static func url(_ lens: LensKind, _ iso: Float, _ shutter: Double) -> URL { root.appendingPathComponent("\(lens.rawValue)-\(Int(iso))-\(Int((shutter * 1000).rounded())).half") }

  static func save(_ v: [Float16], _ lens: LensKind, _ iso: Float, _ shutter: Double) throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try v.withUnsafeBytes { try Data($0).write(to: url(lens, iso, shutter)) }
  }

  static func load(_ gpu: GPU, _ lens: LensKind, _ iso: Float, _ shutter: Double, count: Int) -> MTLBuffer? {
    guard let d = try? Data(contentsOf: url(lens, iso, shutter)), d.count == count * 2, let b = try? gpu.buffer(Float16.self, count) else { return nil }
    d.withUnsafeBytes { b.contents().copyMemory(from: $0.baseAddress!, byteCount: d.count) }
    return b
  }

  static var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }
  static func clear() { try? FileManager.default.removeItem(at: root) }
}
