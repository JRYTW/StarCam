import Metal
import StarCore
import simd

enum EngineError: LocalizedError {
  case noGPU, noMemory, noCamera, noAccess, noRAW, captureFailed(String), noStars, damagedFile

  var errorDescription: String? {
    switch self {
    case .noGPU: return "這台裝置無法使用圖形處理器。"
    case .noMemory: return "記憶體不足。請關閉其他 App 後再試一次。"
    case .noCamera: return "找不到可用的相機。"
    case .noAccess: return "沒有相機權限。請到「設定 › StarCam」開啟相機。"
    case .noRAW: return "這顆鏡頭不支援 RAW 拍攝。"
    case .captureFailed(let why): return "拍攝失敗：\(why)"
    case .noStars: return "找不到足夠的星星。請確認天空沒有雲、鏡頭沒有被擋住，附近也沒有燈光。"
    case .damagedFile: return "檔案無法讀取。"
    }
  }
}

/// The compiled shaders and what is needed to run them.
final class GPU {
  static let shared = try? GPU()

  let device: MTLDevice
  private let queue: MTLCommandQueue
  private var pipelines: [String: MTLComputePipelineState] = [:]

  private init() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary() else { throw EngineError.noGPU }
    self.device = device
    self.queue = queue
    for name in library.functionNames {
      if let f = library.makeFunction(name: name) { pipelines[name] = try device.makeComputePipelineState(function: f) }
    }
  }

  func buffer<T>(_ type: T.Type, _ count: Int) throws -> MTLBuffer {
    guard let b = device.makeBuffer(length: max(16, count * MemoryLayout<T>.stride), options: .storageModeShared) else { throw EngineError.noMemory }
    return b
  }

  func buffer<T>(_ values: [T]) throws -> MTLBuffer {
    let b = try buffer(T.self, values.count)
    values.withUnsafeBytes { if let p = $0.baseAddress { b.contents().copyMemory(from: p, byteCount: $0.count) } }
    return b
  }

  /// Runs what `body` records, and waits for it.
  func run(_ body: (Recorder) throws -> Void) throws {
    guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { throw EngineError.noGPU }
    do {
      try body(Recorder(gpu: self, encoder: encoder))
    } catch {
      encoder.endEncoding()
      throw error
    }
    encoder.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    if let e = commands.error { throw EngineError.captureFailed(e.localizedDescription) }
  }

  struct Recorder {
    let gpu: GPU
    let encoder: MTLComputeCommandEncoder

    enum Argument {
      case buffer(MTLBuffer)
      case bytes(Data)
    }

    func callAsFunction(_ name: String, _ width: Int, _ height: Int, _ arguments: Argument...) throws {
      guard let p = gpu.pipelines[name] else { throw EngineError.noGPU }
      encoder.setComputePipelineState(p)
      for (i, a) in arguments.enumerated() {
        switch a {
        case .buffer(let b): encoder.setBuffer(b, offset: 0, index: i)
        case .bytes(let d): d.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: d.count, index: i) }
        }
      }
      let w = p.threadExecutionWidth
      encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: max(1, min(8, p.maxTotalThreadsPerThreadgroup / w)), depth: 1))
    }
  }
}

extension GPU.Recorder.Argument {
  static func value<T>(_ v: T) -> Self { withUnsafeBytes(of: v) { .bytes(Data($0)) } }
  static func values<T>(_ v: [T]) -> Self { v.withUnsafeBytes { .bytes(Data($0)) } }
}

// Laid out like the structs in Shaders.metal: only groups of four.

struct RawParams {
  var size: SIMD4<UInt32>
  var pattern: SIMD4<UInt32>
  var black: SIMD4<Float>
  var gain: SIMD4<Float>
  var hot: SIMD4<Float>
}

struct StackParams {
  var size: SIMD4<UInt32>
  var mask: SIMD4<UInt32>
  var noise: SIMD4<Float>
}

struct LookParams {
  var size: SIMD4<UInt32>
  var layers: SIMD4<UInt32>
  var mask: SIMD4<UInt32>
  var gain: SIMD4<Float>
  var range: SIMD4<Float>
  var light: SIMD4<Float>
  var extra: SIMD4<Float>
  var detail: SIMD4<Float>
  var scale: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
  var glow: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
}

/// A picture in linear light with four half-precision values per pixel; the fourth is the share of frames that have seen it.
final class HalfImage: LinearImage {
  let width: Int, height: Int
  let buffer: MTLBuffer

  init(width: Int, height: Int, buffer: MTLBuffer) {
    self.width = width
    self.height = height
    self.buffer = buffer
  }

  convenience init(_ gpu: GPU, width: Int, height: Int) throws {
    self.init(width: width, height: height, buffer: try gpu.buffer(SIMD4<Float16>.self, width * height))
  }

  var pixels: UnsafeMutablePointer<SIMD4<Float16>> { buffer.contents().bindMemory(to: SIMD4<Float16>.self, capacity: width * height) }

  func at(_ x: Int, _ y: Int) -> SIMD4<Float> { SIMD4<Float>(pixels[min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)]) }

  func cubic(_ x: Float, _ y: Float) -> SIMD3<Float> {
    let ix = Int(x.rounded(.down)), iy = Int(y.rounded(.down))
    func weights(_ t: Float) -> SIMD4<Float> {
      let t2 = t * t, t3 = t2 * t
      let a: Float = -0.5 * t + t2 - 0.5 * t3, b: Float = 1 - 2.5 * t2 + 1.5 * t3
      let c: Float = 0.5 * t + 2 * t2 - 1.5 * t3, d: Float = -0.5 * t2 + 0.5 * t3
      return SIMD4<Float>(a, b, c, d)
    }
    let wx = weights(x - Float(ix)), wy = weights(y - Float(iy))
    var sum = SIMD4<Float>.zero, lo = SIMD4<Float>(repeating: .infinity), hi = -lo
    for j in 0..<4 {
      var row = SIMD4<Float>.zero
      for i in 0..<4 {
        let v = at(ix + i - 1, iy + j - 1)
        row += v * wx[i]
        if i == 1 || i == 2, j == 1 || j == 2 {
          lo = simd_min(lo, v)
          hi = simd_max(hi, v)
        }
      }
      sum += row * wy[j]
    }
    let slack = (hi - lo) * 0.25, c = simd_clamp(sum, lo - slack, hi + slack)
    return SIMD3(c.x, c.y, c.z)
  }

  /// A small copy, and how well each part of it is covered.
  func small(_ factor: Int) -> (image: RGBImage, coverage: Plane) {
    let w = width / factor, h = height / factor, n = 1 / Float(factor * factor), p = pixels
    var image = RGBImage(width: w, height: h), coverage = Plane(width: w, height: h)
    for y in 0..<h {
      for x in 0..<w {
        var s = SIMD4<Float>.zero
        for j in 0..<factor { for i in 0..<factor { s += SIMD4<Float>(p[(y * factor + j) * width + x * factor + i]) } }
        s *= n
        image.r[x, y] = s.x
        image.g[x, y] = s.y
        image.b[x, y] = s.z
        coverage[x, y] = s.w
      }
    }
    return (image, coverage)
  }
}
