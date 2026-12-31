import CoreLocation
import CoreMotion
import StarCore
import SwiftUI

/// How the phone lies, and whether it lies still.
@MainActor
final class MotionMonitor: ObservableObject {
  @Published private(set) var isFaceDown = false
  @Published private(set) var isStill = false
  /// World (x north, y west, z up) to the axes of the phone, row by row.
  @Published private(set) var worldToDevice: [Double]?
  /// Degrees by which the long side is off the horizon.
  @Published private(set) var roll = 0.0
  private(set) var gravity = SIMD3<Double>(0, -1, 0)
  private let manager = CMMotionManager()
  private var quietSince: Date?

  func start() {
    guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
    manager.deviceMotionUpdateInterval = 0.1
    let frames = CMMotionManager.availableAttitudeReferenceFrames()
    let frame: CMAttitudeReferenceFrame = frames.contains(.xTrueNorthZVertical) ? .xTrueNorthZVertical : frames.contains(.xMagneticNorthZVertical) ? .xMagneticNorthZVertical : .xArbitraryZVertical
    manager.startDeviceMotionUpdates(using: frame, to: .main) { [weak self] m, _ in
      guard let m else { return }
      MainActor.assumeIsolated { self?.update(m) }
    }
  }

  func stop() { manager.stopDeviceMotionUpdates() }

  private func update(_ m: CMDeviceMotion) {
    let g = SIMD3(m.gravity.x, m.gravity.y, m.gravity.z)
    gravity = g
    // Lying on the screen, the earth pulls out of the front.
    let down = g.z > 0.93
    if down != isFaceDown { isFaceDown = down }
    let a = m.userAcceleration, r = m.rotationRate
    let calm = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot() < 0.03 && (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot() < 0.05
    if calm { quietSince = quietSince ?? Date() } else { quietSince = nil }
    let still = quietSince.map { Date().timeIntervalSince($0) > 1.5 } ?? false
    if still != isStill { isStill = still }

    // Which way round the matrix is meant can be told by gravity, which must come out as (0, 0, -1) turned into the phone.
    let q = m.attitude.rotationMatrix
    let rows = [q.m11, q.m12, q.m13, q.m21, q.m22, q.m23, q.m31, q.m32, q.m33]
    let turned = [q.m11, q.m21, q.m31, q.m12, q.m22, q.m32, q.m13, q.m23, q.m33]
    func miss(_ k: [Double]) -> Double { abs(-k[2] - g.x) + abs(-k[5] - g.y) + abs(-k[8] - g.z) }
    worldToDevice = miss(rows) <= miss(turned) ? rows : turned
    let angle = abs(g.x) > abs(g.y) ? atan2(g.y, abs(g.x)) : atan2(g.x, abs(g.y))
    roll = angle * 180 / .pi
  }

  /// Camera (x and y of the stored picture, z forward) to world.
  var cameraToWorld: Rotation {
    guard let m = worldToDevice else { return Rotation(x: [1, 0, 0], y: [0, 1, 0], z: [0, 0, 1]) }
    // The rows of the matrix are the axes of the phone in the world.
    let right = SIMD3(m[0], m[1], m[2]), up = SIMD3(m[3], m[4], m[5]), out = SIMD3(m[6], m[7], m[8])
    // The picture lies on its side in the sensor: its x runs down the phone, its y to the left.
    return Rotation(x: -up, y: -right, z: -out)
  }

  /// Where the sky is in the stored picture.
  var upInPicture: UpDirection { UpDirection(gravityX: -gravity.y, gravityY: -gravity.x) }
}

@MainActor
final class PlaceFinder: NSObject, ObservableObject, CLLocationManagerDelegate {
  @Published private(set) var place: Astro.Place?
  @Published private(set) var isDenied = false
  private let manager = CLLocationManager()
  private var isFixed = false

  override init() {
    super.init()
    manager.delegate = self
    // A kilometre is nothing for the sky.
    manager.desiredAccuracy = kCLLocationAccuracyKilometer
    if let d = UserDefaults.standard.data(forKey: "place"), let p = try? JSONDecoder().decode(Astro.Place.self, from: d) { place = p }
  }

  func use(_ p: Astro.Place) {
    place = p
    isFixed = true
  }

  func start() {
    if isFixed { return }
    if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() } else { manager.requestLocation() }
  }

  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    let s = manager.authorizationStatus
    Task { @MainActor in
      isDenied = s == .denied || s == .restricted
      if s == .authorizedWhenInUse || s == .authorizedAlways { self.manager.requestLocation() }
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations list: [CLLocation]) {
    guard let c = list.last?.coordinate else { return }
    Task { @MainActor in
      place = Astro.Place(latitude: c.latitude, longitude: c.longitude)
      UserDefaults.standard.set(try? JSONEncoder().encode(place), forKey: "place")
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
