import AVFoundation
import CoreMedia
import ImageIO
import Metal
import StarCore

enum LensKind: String, Codable, CaseIterable, Identifiable {
  case ultraWide, wide, tele
  var id: String { rawValue }
  var type: AVCaptureDevice.DeviceType {
    switch self {
    case .ultraWide: return .builtInUltraWideCamera
    case .wide: return .builtInWideAngleCamera
    case .tele: return .builtInTelephotoCamera
    }
  }
  var name: String {
    switch self {
    case .ultraWide: return "超廣角"
    case .wide: return "主鏡頭"
    case .tele: return "望遠"
    }
  }
  var device: AVCaptureDevice? { AVCaptureDevice.default(type, for: .video, position: .back) }
}

/// The camera itself. All work on the session happens on one queue.
final class CameraController: NSObject {
  struct Facts {
    var kind: LensKind
    var maxExposure: Double, minExposure: Double
    var isoRange: ClosedRange<Float>
    var canFocus: Bool
    var hasRAW: Bool
    var aperture: Float
    /// Degrees across the long side.
    var fieldOfView: Double
  }

  let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "starcam.session")
  private let videoQueue = DispatchQueue(label: "starcam.video")
  private let photo = AVCapturePhotoOutput()
  private let video = AVCaptureVideoDataOutput()
  private var input: AVCaptureDeviceInput?
  private(set) var facts: Facts?
  private var requests: [Int64: PhotoRequest] = [:]
  private let lock = NSLock()
  private var onVideo: ((CMSampleBuffer) -> Void)?
  private let gpu: GPU
  private var configured = false

  init(_ gpu: GPU) {
    self.gpu = gpu
    super.init()
  }

  static func authorize() async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized: return true
    case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
    default: return false
    }
  }

  static var available: [LensKind] { LensKind.allCases.filter { $0.device != nil } }

  private func onQueue<T>(_ body: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result { try body() }) } }
  }

  // MARK: Set-up

  @discardableResult
  func use(_ kind: LensKind) async throws -> Facts {
    try await onQueue { [self] in
      if let facts, facts.kind == kind, session.isRunning { return facts }
      guard let device = kind.device else { throw EngineError.noCamera }
      session.beginConfiguration()
      var open = true
      defer { if open { session.commitConfiguration() } }
      session.sessionPreset = .photo
      if let input { session.removeInput(input) }
      let new = try AVCaptureDeviceInput(device: device)
      guard session.canAddInput(new) else { throw EngineError.noCamera }
      session.addInput(new)
      input = new
      if !configured {
        guard session.canAddOutput(photo), session.canAddOutput(video) else { throw EngineError.noCamera }
        session.addOutput(photo)
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        video.alwaysDiscardsLateVideoFrames = true
        video.automaticallyConfiguresOutputBufferDimensions = false
        video.deliversPreviewSizedOutputBuffers = false
        video.setSampleBufferDelegate(self, queue: videoQueue)
        session.addOutput(video)
        configured = true
      }
      if photo.isAppleProRAWSupported { photo.isAppleProRAWEnabled = false }
      session.commitConfiguration()
      open = false

      // The format of the preset is made for photos. Only a format that exposes longer is better for the night.
      let hadRAW = rawFormat != nil
      if let better = device.formats.filter({ f in
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription), now = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        return f.isHighestPhotoQualitySupported && d.width == now.width && d.height == now.height
      }).max(by: { $0.maxExposureDuration < $1.maxExposureDuration }), better.maxExposureDuration > device.activeFormat.maxExposureDuration {
        let old = device.activeFormat
        try device.lockForConfiguration()
        device.activeFormat = better
        if hadRAW, rawFormat == nil { device.activeFormat = old }
        device.unlockForConfiguration()
      }
      if !session.isRunning { session.startRunning() }

      let f = device.activeFormat
      let result = Facts(kind: kind, maxExposure: f.maxExposureDuration.seconds, minExposure: f.minExposureDuration.seconds, isoRange: f.minISO...f.maxISO,
                         canFocus: device.isLockingFocusWithCustomLensPositionSupported, hasRAW: rawFormat != nil, aperture: device.lensAperture, fieldOfView: Double(f.videoFieldOfView))
      facts = result
      return result
    }
  }

  private static let patterns: [OSType: BayerPattern] = [
    kCVPixelFormatType_14Bayer_RGGB: .rggb, kCVPixelFormatType_14Bayer_GRBG: .grbg, kCVPixelFormatType_14Bayer_GBRG: .gbrg, kCVPixelFormatType_14Bayer_BGGR: .bggr,
  ]
  private var rawFormat: OSType? { photo.availableRawPhotoPixelFormatTypes.first { Self.patterns[$0] != nil } }

  func stop() { queue.async { [session] in if session.isRunning { session.stopRunning() } } }

  private func configure(_ body: @escaping (AVCaptureDevice) -> Void) async throws {
    try await onQueue { [self] in
      guard let device = input?.device else { throw EngineError.noCamera }
      try device.lockForConfiguration()
      body(device)
      device.unlockForConfiguration()
    }
  }

  /// Waits until the sensor really works with the new values.
  func expose(seconds: Double, iso: Float) async throws {
    let device = try await onQueue { [self] () -> AVCaptureDevice in
      guard let device = input?.device else { throw EngineError.noCamera }
      try device.lockForConfiguration()
      return device
    }
    let f = device.activeFormat
    let t = min(max(CMTime(seconds: seconds, preferredTimescale: 1_000_000), f.minExposureDuration), f.maxExposureDuration)
    let value = min(max(iso, f.minISO), f.maxISO)
    // The video goes no faster than the exposure, and as slow as the format allows.
    if let slowest = f.videoSupportedFrameRateRanges.map(\.maxFrameDuration).max(by: { $0 < $1 }) {
      device.activeVideoMaxFrameDuration = min(max(t, CMTime(value: 1, timescale: 30)), slowest)
    }
    let waiting = Once()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      device.setExposureModeCustom(duration: t, iso: value) { _ in waiting.run { c.resume() } }
      // It answers with the next frame. Without frames it never would.
      queue.asyncAfter(deadline: .now() + seconds * 3 + 3) { waiting.run { c.resume() } }
    }
    device.unlockForConfiguration()
  }

  func automaticExposure() async throws {
    try await configure { d in
      d.activeVideoMaxFrameDuration = .invalid
      if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
      if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
    }
  }

  func focus(_ position: Float) async throws {
    guard facts?.canFocus == true else { return }
    let device = try await onQueue { [self] () -> AVCaptureDevice in
      guard let device = input?.device else { throw EngineError.noCamera }
      try device.lockForConfiguration()
      return device
    }
    let waiting = Once()
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      device.setFocusModeLocked(lensPosition: min(max(position, 0), 1)) { _ in waiting.run { c.resume() } }
      queue.asyncAfter(deadline: .now() + 4) { waiting.run { c.resume() } }
    }
    device.unlockForConfiguration()
  }

  func whiteBalance(kelvin: Float) async throws {
    try await configure { d in
      guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
      var g = d.deviceWhiteBalanceGains(for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: kelvin, tint: 0))
      let most = d.maxWhiteBalanceGain
      g.redGain = min(max(g.redGain, 1), most)
      g.greenGain = min(max(g.greenGain, 1), most)
      g.blueGain = min(max(g.blueGain, 1), most)
      d.setWhiteBalanceModeLocked(with: g)
    }
  }

  // MARK: Raw

  /// One raw exposure. The DNG file is only made when somebody wants to have it: that takes time and battery.
  func capture(dng: Bool) async throws -> (frame: SensorFrame, info: DNGInfo?) {
    let request = PhotoRequest(gpu: gpu, dng: dng)
    return try await withCheckedThrowingContinuation { c in
      request.done = { [weak self] id, result in
        self?.lock.lock()
        self?.requests[id] = nil
        self?.lock.unlock()
        c.resume(with: result)
      }
      queue.async { [self] in
        guard session.isRunning, let format = rawFormat else { return c.resume(throwing: EngineError.noRAW) }
        let s = AVCapturePhotoSettings(rawPixelFormatType: format)
        s.flashMode = .off
        s.photoQualityPrioritization = .speed
        lock.lock()
        requests[s.uniqueID] = request
        lock.unlock()
        photo.capturePhoto(with: s, delegate: request)
      }
    }
  }

  private final class PhotoRequest: NSObject, AVCapturePhotoCaptureDelegate {
    let gpu: GPU, dng: Bool
    var done: ((Int64, Result<(frame: SensorFrame, info: DNGInfo?), Error>) -> Void)?
    private var result: Result<(frame: SensorFrame, info: DNGInfo?), Error>?

    init(gpu: GPU, dng: Bool) {
      self.gpu = gpu
      self.dng = dng
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
      if let error { result = .failure(error); return }
      guard photo.isRawPhoto, let pixels = photo.pixelBuffer, let pattern = CameraController.patterns[CVPixelBufferGetPixelFormatType(pixels)] else { return }
      result = Result {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { throw EngineError.captureFailed("沒有影像資料") }
        let row = CVPixelBufferGetBytesPerRow(pixels), h = CVPixelBufferGetHeight(pixels) & ~1, w = CVPixelBufferGetWidth(pixels) & ~1
        let copy = try gpu.buffer(UInt8.self, row * h)
        memcpy(copy.contents(), base, row * h)
        let file = dng ? photo.fileDataRepresentation() : nil
        let frame = SensorFrame(kind: .raw(pattern: pattern), data: copy, width: w, height: h, row: row / 2, time: photo.timestamp.seconds, dng: file)
        return (frame, file.flatMap { DNGInfo($0) } ?? Self.info(photo.metadata))
      }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
      let end = result ?? .failure(error ?? EngineError.captureFailed("相機沒有交出 RAW"))
      done?(settings.uniqueID, end)
      done = nil
    }

    private static func info(_ metadata: [String: Any]) -> DNGInfo? {
      guard let d = metadata[kCGImagePropertyDNGDictionary as String] as? [String: Any] else { return nil }
      func list(_ k: CFString) -> [Double] {
        if let a = d[k as String] as? [NSNumber] { return a.map(\.doubleValue) }
        if let n = d[k as String] as? NSNumber { return [n.doubleValue] }
        return []
      }
      var i = DNGInfo()
      i.black = list(kCGImagePropertyDNGBlackLevel)
      i.white = list(kCGImagePropertyDNGWhiteLevel).first
      i.neutral = list(kCGImagePropertyDNGAsShotNeutral)
      let two = list(kCGImagePropertyDNGColorMatrix2)
      i.colorMatrix = two.count == 9 ? two : list(kCGImagePropertyDNGColorMatrix1)
      return i.white == nil ? nil : i
    }
  }

  // MARK: Video

  /// Frames of the video in full size. Between them no light is lost, so light trails have no gaps.
  func videoFrames() -> AsyncStream<SensorFrame> {
    AsyncStream(bufferingPolicy: .bufferingNewest(2)) { c in
      let gpu = gpu
      videoQueue.async { [self] in
        onVideo = { sample in if let f = Self.copy(sample, gpu) { c.yield(f) } }
      }
      c.onTermination = { [weak self] _ in self?.videoQueue.async { self?.onVideo = nil } }
    }
  }

  private static func copy(_ sample: CMSampleBuffer, _ gpu: GPU) -> SensorFrame? {
    guard let pixels = CMSampleBufferGetImageBuffer(sample), CVPixelBufferGetPlaneCount(pixels) == 2 else { return nil }
    CVPixelBufferLockBaseAddress(pixels, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
    func plane(_ i: Int) -> (MTLBuffer, Int)? {
      let row = CVPixelBufferGetBytesPerRowOfPlane(pixels, i), h = CVPixelBufferGetHeightOfPlane(pixels, i)
      guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, i), let b = try? gpu.buffer(UInt8.self, row * h) else { return nil }
      memcpy(b.contents(), base, row * h)
      return (b, row)
    }
    guard let (y, yRow) = plane(0), let (c, cRow) = plane(1) else { return nil }
    return SensorFrame(kind: .video(chroma: c, chromaRow: cRow), data: y, width: CVPixelBufferGetWidth(pixels) & ~1, height: CVPixelBufferGetHeight(pixels) & ~1,
                       row: yRow, time: CMSampleBufferGetPresentationTimeStamp(sample).seconds, dng: nil)
  }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
  func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) { onVideo?(sample) }
}

/// Runs only the first of several calls.
final class Once {
  private var isDone = false
  private let lock = NSLock()
  func run(_ body: () -> Void) {
    lock.lock()
    let first = !isDone
    isDone = true
    lock.unlock()
    if first { body() }
  }
}
