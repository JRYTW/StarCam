import AVFoundation
import StarCore
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
  @Published var settings = CaptureSettings.load() { didSet { if settings != oldValue { settings.save() } } }
  @Published var shots: [Shot] = []
  @Published private(set) var facts: CameraController.Facts?
  @Published var problem: String?

  let motion = MotionMonitor()
  let places = PlaceFinder()
  let gpu = GPU.shared
  let director: CaptureDirector?
  private var isLooking = false

  init() {
    if let gpu {
      director = CaptureDirector(gpu: gpu, camera: CameraController(gpu), motion: motion, places: places)
    } else {
      director = nil
    }
#if DEBUG
    if Demo.isOn {
      places.use(Demo.place)
      if let gpu { try? Demo.makeShot(gpu) }
    }
#endif
    reload()
  }

  func reload() { shots = ShotStore.shared.list() }

  func delete(_ s: Shot) {
    ShotStore.shared.delete(s.id)
    reload()
  }

  /// Starts the viewfinder with the chosen lens.
  func look() async {
    guard let director, !director.phase.isBusy, !isLooking else { return }
    isLooking = true
    defer { isLooking = false }
    guard await CameraController.authorize() else { problem = EngineError.noAccess.localizedDescription; return }
    do {
      if LensKind.wide.device != nil, settings.lens.device == nil { settings.lens = .wide }
      facts = try await director.camera.use(settings.lens)
      try await applyManual()
    } catch { problem = error.localizedDescription }
  }

  /// What is set by hand can be seen in the viewfinder at once.
  func applyManual() async throws {
    guard let director, let facts, !director.phase.isBusy else { return }
    if settings.shutter == nil, settings.iso == nil {
      try await director.camera.automaticExposure()
    } else {
      try await director.camera.expose(seconds: settings.shutter ?? facts.maxExposure, iso: settings.iso ?? 1600)
    }
    if let f = settings.focus { try await director.camera.focus(f) }
  }

  func plan(for date: Date = Date()) -> NightPlan? { places.place.map { NightPlan(date: date, place: $0) } }
}
