import AVFoundation
import CoreGraphics
import ImageIO
import Photos
import StarCore
import UIKit
import UniformTypeIdentifiers

enum ExportFormat: String, CaseIterable, Identifiable {
  case jpeg, heic, tiff, fits
  var id: String { rawValue }
  var name: String {
    switch self {
    case .jpeg: return "JPEG"
    case .heic: return "HEIC"
    case .tiff: return "TIFF 16 位元"
    case .fits: return "FITS 線性資料"
    }
  }
  var note: String {
    switch self {
    case .jpeg: return "分享用"
    case .heic: return "檔案較小"
    case .tiff: return "給 Lightroom、Photoshop 繼續修"
    case .fits: return "給 Siril、PixInsight，未經拉伸"
    }
  }
}

struct Exporter {
  let gpu: GPU

  static func orientation(_ up: UpDirection) -> CGImagePropertyOrientation {
    switch up {
    case .top: return .up
    case .right: return .left
    case .bottom: return .down
    case .left: return .right
    }
  }

  static func uiOrientation(_ up: UpDirection) -> UIImage.Orientation {
    switch up {
    case .top: return .up
    case .right: return .left
    case .bottom: return .down
    case .left: return .right
    }
  }

  static func crop(_ i: CGImage, _ margin: Int) -> CGImage {
    margin > 0 ? i.cropping(to: CGRect(x: margin, y: margin, width: i.width - 2 * margin, height: i.height - 2 * margin)) ?? i : i
  }

  static func write(_ image: CGImage, to url: URL, type: UTType, up: UpDirection, shot: Shot?, quality: Double = 0.95) throws {
    guard let d = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { throw EngineError.damagedFile }
    var p: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality, kCGImagePropertyOrientation: orientation(up).rawValue]
    if let shot {
      let f = DateFormatter()
      f.locale = Locale(identifier: "en_US_POSIX")
      f.dateFormat = "yyyy:MM:dd HH:mm:ss"
      p[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifExposureTime: shot.shutter, kCGImagePropertyExifISOSpeedRatings: [Int(shot.iso)],
                                           kCGImagePropertyExifDateTimeOriginal: f.string(from: shot.date),
                                           kCGImagePropertyExifUserComment: "StarCam: \(shot.frames) x \(String(format: "%.2f", shot.shutter)) s"] as [CFString: Any]
    }
    CGImageDestinationAddImage(d, image, p as CFDictionary)
    guard CGImageDestinationFinalize(d) else { throw EngineError.damagedFile }
  }

  func export(_ shot: Shot, _ layers: Layers, as format: ExportFormat) throws -> URL {
    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let ending = [ExportFormat.jpeg: "jpg", .heic: "heic", .tiff: "tif", .fits: "fits"][format]!
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("StarCam-\(stamp.string(from: shot.date)).\(ending)")
    try? FileManager.default.removeItem(at: url)
    switch format {
    case .jpeg, .heic:
      let i = Self.crop(try Renderer(gpu).image(layers, shot.look, shot.gradient, step: 1), shot.margin)
      try Self.write(i, to: url, type: format == .jpeg ? .jpeg : .heic, up: shot.up, shot: shot)
    case .tiff:
      let d = try Renderer(gpu).deep(layers, shot.look, shot.gradient, margin: shot.margin)
      let t = Self.turned(d.rgb, d.width, d.height, shot.up)
      let profile = CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData() as Data?
      try TIFF.encode16(width: t.width, height: t.height, rgb: t.rgb, description: "StarCam", profile: profile).write(to: url)
    case .fits:
      let i = layers.sky ?? layers.trails ?? layers.ground!
      let p = i.pixels, n = i.width * i.height
      let planes = (0..<3).map { c in (0..<n).map { Float(p[$0][c]) } }
      let cards = [("EXPTIME", String(format: "%20.3f", shot.seconds)), ("STACKCNT", String(format: "%20d", shot.frames)), ("CREATOR", FITS.text("StarCam"))]
      try FITS.encode(width: i.width, height: i.height, planes: planes, cards: cards).write(to: url)
    }
    return url
  }

  /// Turns the picture so that the sky is at the top: many programs ignore the note about it.
  static func turned(_ rgb: [UInt16], _ w: Int, _ h: Int, _ up: UpDirection) -> (rgb: [UInt16], width: Int, height: Int) {
    guard up != .top else { return (rgb, w, h) }
    let side = up == .left || up == .right, nw = side ? h : w, nh = side ? w : h
    var out = [UInt16](repeating: 0, count: rgb.count)
    for y in 0..<nh {
      for x in 0..<nw {
        let (sx, sy): (Int, Int)
        switch up {
        case .bottom: (sx, sy) = (w - 1 - x, h - 1 - y)
        case .left: (sx, sy) = (y, h - 1 - x)
        case .right: (sx, sy) = (w - 1 - y, x)
        case .top: (sx, sy) = (x, y)
        }
        for c in 0..<3 { out[(y * nw + x) * 3 + c] = rgb[(sy * w + sx) * 3 + c] }
      }
    }
    return (out, nw, nh)
  }

  static func saveToPhotos(_ url: URL, video: Bool = false) async throws {
    guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { throw EngineError.captureFailed("沒有「加入照片」的權限") }
    try await PHPhotoLibrary.shared().performChanges {
      PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: url, options: nil)
    }
  }
}

/// A film of the night: one picture per frame of the stack.
final class TimeLapseWriter {
  let url: URL
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let adaptor: AVAssetWriterInputPixelBufferAdaptor
  private let width: Int, height: Int
  private(set) var count = 0

  init(url: URL, width: Int, height: Int, up: UpDirection) throws {
    self.url = url
    self.width = width & ~1
    self.height = height & ~1
    try? FileManager.default.removeItem(at: url)
    writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: self.width, AVVideoHeightKey: self.height])
    input.expectsMediaDataInRealTime = false
    let turn: [UpDirection: CGFloat] = [.top: 0, .right: -.pi / 2, .bottom: .pi, .left: .pi / 2]
    input.transform = CGAffineTransform(rotationAngle: turn[up]!)
    adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: self.width, kCVPixelBufferHeightKey as String: self.height])
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? EngineError.damagedFile }
    writer.startSession(atSourceTime: .zero)
  }

  func add(_ image: CGImage) {
    guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
    var b: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
    guard let b else { return }
    CVPixelBufferLockBaseAddress(b, [])
    let c = CGContext(data: CVPixelBufferGetBaseAddress(b), width: width, height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b),
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    c?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    CVPixelBufferUnlockBaseAddress(b, [])
    if adaptor.append(b, withPresentationTime: CMTime(value: CMTimeValue(count), timescale: 30)) { count += 1 }
  }

  func finish() async -> Bool {
    input.markAsFinished()
    await writer.finishWriting()
    return writer.status == .completed && count > 1
  }
}
