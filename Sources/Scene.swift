import AppKit
import Compression
import Metal

// Native counterpart to Data/Parsers/TextureParser.cpp. Only the largest
// mip of each image is needed for desktop compositing.
private struct Reader {
  let data: Data
  var offset = 0
  mutating func skip(_ n: Int) throws {
    guard n <= data.count - offset else { throw Failure("Truncated texture.") }
    offset += n
  }
  mutating func take(_ n: Int) throws -> Data {
    guard n <= data.count - offset else { throw Failure("Truncated texture.") }
    defer { offset += n }
    return data.subdata(in: offset..<(offset + n))
  }
  mutating func int() throws -> Int {
    try take(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
  }
  mutating func float() throws -> CGFloat {
    let value = Float(bitPattern: UInt32(try int()))
    guard value.isFinite else { throw Failure("Invalid frame.") }
    return CGFloat(value)
  }
  mutating func tag() throws -> String {
    String(decoding: try take(9).prefix(8), as: UTF8.self)
  }
  mutating func textureHeader() throws -> (format: Int, flags: Int) {
    guard try tag() == "TEXV0005", try tag() == "TEXI0001" else {
      throw Failure("Unknown TEX header.")
    }
    return try (int(), int())
  }
}

private final class BlockDecoder {
  let device: MTLDevice
  let pipeline: MTLComputePipelineState
  let queue: MTLCommandQueue
  static let shared = try? BlockDecoder()

  init() throws {
    let source = """
      #include <metal_stdlib>
      using namespace metal;
      kernel void decode(texture2d<float, access::read> src [[texture(0)]],
                         device uchar4 *out [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
          out[p.y * src.get_width() + p.x] = uchar4(src.read(p) * 255.0f + 0.5f);
      }
      """
    guard let gpu = MTLCreateSystemDefaultDevice(), gpu.supportsBCTextureCompression,
      let queue = gpu.makeCommandQueue(),
      let fn = try gpu.makeLibrary(source: source, options: nil).makeFunction(name: "decode")
    else { throw Failure("BC texture compression unavailable.") }
    self.device = gpu
    self.queue = queue
    pipeline = try gpu.makeComputePipelineState(function: fn)
  }

  func decode(_ data: Data, _ format: Int, _ w: Int, _ h: Int) throws -> Data {
    let formats: [Int: MTLPixelFormat] = [
      4: .bc3_rgba, 6: .bc2_rgba, 7: .bc1_rgba, 12: .bc7_rgbaUnorm,
    ]
    let row = ((w + 3) / 4) * (format == 7 ? 8 : 16)
    guard let pixel = formats[format], data.count == row * ((h + 3) / 4) else {
      throw Failure("Unsupported texture format \(format).")
    }
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: pixel, width: w, height: h, mipmapped: false)
    desc.storageMode = .shared
    guard let tex = device.makeTexture(descriptor: desc),
      let output = device.makeBuffer(length: w * h * 4, options: .storageModeShared),
      let cmd = queue.makeCommandBuffer(), let encoder = cmd.makeComputeCommandEncoder()
    else { throw Failure("Metal allocation failed.") }
    data.withUnsafeBytes {
      tex.replace(
        region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!,
        bytesPerRow: row)
    }
    encoder.setComputePipelineState(pipeline)
    encoder.setTexture(tex, index: 0)
    encoder.setBuffer(output, offset: 0, index: 0)
    encoder.dispatchThreads(
      MTLSize(width: w, height: h, depth: 1),
      threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    encoder.endEncoding()
    cmd.commit()
    cmd.waitUntilCompleted()
    if let error = cmd.error { throw error }
    return Data(bytes: output.contents(), count: output.length)
  }
}

struct Texture {
  var images: [CGImage] = []
  var times: [NSNumber] = []
  var duration = 0.0

  static func clampsUVs(_ path: String, in assets: Assets) throws -> Bool {
    var reader = Reader(data: try assets.header(path, length: 26))
    // Upstream TextureFlags_ClampUVs and TextureFlags_ClampUVsBorder.
    return try reader.textureHeader().flags & (2 | 8) != 0
  }

  static func image(_ data: Data, format: Int, width: Int, height: Int) throws -> CGImage {
    if let src = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(src, 0, nil)
    {
      return image
    }
    var rgba = data
    if format == 8 || format == 9 {
      let channels = format == 8 ? 2 : 1
      guard data.count == width * height * channels else { throw Failure("Invalid mask pixels.") }
      rgba = Data(count: width * height * 4)
      rgba.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
        data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
          for i in 0..<(width * height) {
            dst[4 * i] = src[channels * i]
            dst[4 * i + 1] = src[channels * i + channels - 1]
            dst[4 * i + 2] = src[channels * i]
            dst[4 * i + 3] = 255
          }
        }
      }
    } else if format != 0 {
      guard let decoder = BlockDecoder.shared else { throw Failure("BC textures require Metal.") }
      rgba = try decoder.decode(data, format, width, height)
    }
    guard rgba.count == width * height * 4, let provider = CGDataProvider(data: rgba as CFData),
      let image = CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
        decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { throw Failure("Invalid texture pixels.") }
    return image
  }

  init(_ data: Data) throws {
    var r = Reader(data: data)
    let (format, flags) = try r.textureHeader()
    _ = try r.take(8)
    let width = try r.int()
    let height = try r.int()
    _ = try r.int()
    let tag = try r.tag()
    let count = try r.int()
    guard ["TEXB0001", "TEXB0002", "TEXB0003", "TEXB0004"].contains(tag), (1...2048).contains(count)
    else { throw Failure("Unknown texture container.") }
    if tag >= "TEXB0003" { _ = try r.int() }
    if tag == "TEXB0004", try r.int() == 1 {
      throw Failure("Embedded video textures are unsupported.")
    }
    var budget = 512 << 20
    for _ in 0..<count {
      try Task.checkCancellation()
      let levels = try r.int()
      guard (1...32).contains(levels) else { throw Failure("Invalid mip count.") }
      for level in 0..<levels {
        let w = try r.int()
        let h = try r.int()
        let compressed = tag == "TEXB0001" ? 0 : try r.int()
        let size = tag == "TEXB0001" ? 0 : try r.int()
        let length = try r.int()
        if level > 0 {
          try r.skip(length)
          continue
        }
        guard (1...16384).contains(w), (1...16384).contains(h), w * h * 4 <= budget,
          size <= budget, length > 0
        else { throw Failure("Invalid or oversized texture.") }
        var pixels = try r.take(length)
        budget -= w * h * 4
        if compressed == 1 {
          guard size > 0 else { throw Failure("Empty compressed texture.") }
          var raw = Data(count: size)
          let n = raw.withUnsafeMutableBytes { dst in
            pixels.withUnsafeBytes { src in
              compression_decode_buffer(
                dst.bindMemory(to: UInt8.self).baseAddress!, size,
                src.bindMemory(to: UInt8.self).baseAddress!, length, nil, COMPRESSION_LZ4_RAW)
            }
          }
          guard n == size else { throw Failure("Corrupt LZ4 texture.") }
          pixels = raw
        }
        let image = try Self.image(pixels, format: format, width: w, height: h)
        images.append(image.cropping(to: CGRect(x: 0, y: 0, width: width, height: height)) ?? image)
      }
    }
    if flags & 4 != 0 {
      let version = try r.tag()
      let frames = try r.int()
      guard ["TEXS0001", "TEXS0002", "TEXS0003"].contains(version), (1...10000).contains(frames)
      else { throw Failure("Unknown animation.") }
      if version == "TEXS0003" { _ = try r.take(8) }
      let sheets = images
      images = []
      var starts: [Double] = []
      for _ in 0..<frames {
        let index = try r.int()
        let delay = try r.float()
        let v = try (0..<6).map { _ in version == "TEXS0001" ? CGFloat(try r.int()) : try r.float()
        }
        guard sheets.indices.contains(index) else { throw Failure("Missing sprite sheet.") }
        let rect = CGRect(x: v[0], y: v[1], width: v[2], height: v[5])
        images.append(sheets[index].cropping(to: rect) ?? sheets[index])
        starts.append(duration)
        duration += max(0.01, Double(delay))
      }
      times = starts.map { NSNumber(value: $0 / duration) }
    }
  }
}

func value(_ raw: Any?) -> Any? { (raw as? JSON)?["value"] ?? raw }
func vector(_ raw: Any?, _ fallback: [CGFloat]) -> [CGFloat] {
  guard let s = value(raw) as? String else { return fallback }
  let numbers = s.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }.map {
    CGFloat($0)
  }
  return numbers.count >= fallback.count && numbers.allSatisfy({ abs($0) < 1e7 })
    ? numbers : fallback
}

struct Scene {
  static func baseTexture(_ model: String, _ assets: Assets, limit: Int = 512 << 20)
    throws -> (name: String, extraPasses: Bool, shader: String?, puppet: String?)
  {
    let definition = try json(assets.read(model, limit: limit))
    guard let material = definition["material"] as? String,
      let passes = try json(assets.read(material, limit: limit))["passes"] as? [JSON],
      let textures = passes.first?["textures"] as? [Any], let first = textures.first,
      let name = first as? String ?? (first as? JSON)?["name"] as? String
    else { throw Failure("No base texture for \(model).") }
    return (
      name, passes.count > 1 || textures.count > 1, passes.first?["shader"] as? String,
      definition["puppet"] as? String
    )
  }

  static func mouseDepth(_ object: JSON, general: JSON?) -> CGPoint {
    guard value(general?["cameraparallax"]) as? Bool == true else { return .zero }
    let amount = value(general?["cameraparallaxamount"]) as? Double ?? 1
    let influence = value(general?["cameraparallaxmouseinfluence"]) as? Double ?? 1
    let depth = vector(object["parallaxDepth"], [0, 0])
    let factor = CGFloat(min(100, max(-100, amount * influence)))
    return CGPoint(x: depth[0] * factor, y: depth[1] * factor)
  }
  struct Item {
    let texture: Texture
    let object: JSON
    let effects: EffectStack?
    let scripts: [String: SceneScript]
  }
  var items: [Item] = []
  var particles: [Int: [ParticleGroup]] = [:]
  var clocks: [Int: [SceneClock]] = [:]
  var lights: [JSON] = []
  let size: CGSize
  let general: JSON?
  let properties: JSON
  var skipped = 0

  init(_ scene: JSON, _ assets: Assets, properties: JSON = [:]) throws {
    self.properties = properties
    general = scene["general"] as? JSON
    let projection = general?["orthogonalprojection"] as? JSON
    var reason = "No supported image layers."
    var cache: [String: Texture] = [:]
    let uploads = EffectTextures()
    var effectBudget = 256 << 20
    var groupCount = 0
    var clockCount = 0
    var scriptBudget = 128
    for (index, object) in (scene["objects"] as? [JSON] ?? []).enumerated() {
      try Task.checkCancellation()
      var scripts = [String: SceneScript]()
      if object["image"] is String {
        for key in SceneScript.keys where scriptBudget > 0 {
          if let script = SceneScript(object[key], key: key) {
            scripts[key] = script
            scriptBudget -= 1
          }
        }
      }
      if value(object["visible"]) as? Bool == false && scripts["visible"] == nil { continue }
      guard let model = object["image"] as? String else {
        if clockCount < 8, let clock = SceneClock(object, assets: assets) {
          clocks[items.count, default: []].append(clock)
          clockCount += 1
          continue
        }
        if object["particle"] is String, groupCount < 64,
          let group = ParticleGroup(object, assets: assets)
        {
          groupCount += 1
          particles[items.count, default: []].append(group)
          continue
        }
        if let light = object["light"], !(light is NSNull), lights.count < 16 {
          lights.append(object)
          continue
        }
        skipped += 1
        continue
      }
      do {
        let base = try Self.baseTexture(model, assets)
        let name = base.name
        if cache[name] == nil {
          cache[name] = try autoreleasepool { try Texture(assets.read("materials/\(name).tex")) }
        }
        let texture = cache[name]!
        let effects =
          texture.duration == 0
          ? EffectStack(
            object, image: texture.images[0], assets: assets, budget: effectBudget,
            general: general, puppet: base.puppet, layer: index, textures: uploads)
          : nil
        effectBudget -= effects?.bytes ?? 0
        items.append(Item(texture: texture, object: object, effects: effects, scripts: scripts))
      } catch {
        skipped += 1
        reason = error.localizedDescription
      }
    }
    let base = items.first?.texture.images.first
    try Task.checkCancellation()
    guard base != nil || !particles.isEmpty || !lights.isEmpty || !clocks.isEmpty else {
      throw Failure("Cannot render scene. \(reason)")
    }
    let w = projection?["width"] as? Int ?? 0
    let h = projection?["height"] as? Int ?? 0
    size = CGSize(width: w > 0 ? w : base?.width ?? 1920, height: h > 0 ? h : base?.height ?? 1080)
  }

  @MainActor
  func render(
    in root: CALayer, surfaces: inout [EffectSurface], trails: inout [CAEmitterLayer],
    scripts: inout [ScriptLayer], overlays: SceneOverlays, motion: Appearance.Motion = .init()
  )
    -> [(CALayer, CGPoint, CGPoint)]
  {
    let scale = max(root.bounds.width / size.width, root.bounds.height / size.height)
    var moving: [(CALayer, CGPoint, CGPoint)] = []
    var remaining = 2048
    for index in 0...items.count {
      for particle in particles[index] ?? [] {
        particle.render(
          in: root, size: size, scale: scale, trails: &trails, remaining: &remaining,
          overlays: overlays, general: general, motion: motion)
      }
      for clock in clocks[index] ?? [] {
        overlays.clocks.append(ClockLayer(clock, in: root, size: size, scale: scale))
      }
      guard index < items.count else { break }
      let item = items[index]
      let layer = CALayer()
      let obj = item.object
      let texture = item.texture
      let image = texture.images[0]
      let origin = vector(obj["origin"], [size.width / 2, size.height / 2])
      let dims = vector(obj["size"], [CGFloat(image.width), CGFloat(image.height)])
      let zoom = vector(obj["scale"], [1, 1])
      let angle = vector(obj["angles"], [0, 0, 0])[2]
      layer.bounds.size = CGSize(
        width: (dims[0] > 0 ? dims[0] : CGFloat(image.width)) * scale,
        height: (dims[1] > 0 ? dims[1] : CGFloat(image.height)) * scale)
      layer.position = CGPoint(
        x: root.bounds.midX + (origin[0] - size.width / 2) * scale,
        y: root.bounds.midY + (origin[1] - size.height / 2) * scale)
      layer.setAffineTransform(
        CGAffineTransform(rotationAngle: angle).scaledBy(x: zoom[0], y: zoom[1]))
      layer.opacity = (value(obj["alpha"]) as? NSNumber)?.floatValue ?? 1
      layer.contents = image
      if texture.duration > 0 {
        let anim = CAKeyframeAnimation(keyPath: "contents")
        anim.values = texture.images
        anim.keyTimes = texture.times
        anim.duration = texture.duration
        anim.calculationMode = .discrete
        anim.repeatCount = .infinity
        layer.add(anim, forKey: "sprites")
      }
      root.addSublayer(layer)
      if let effects = item.effects {
        surfaces.append(EffectSurface(effects, parent: layer, image: image, motion: motion))
      }
      var depth = Self.mouseDepth(obj, general: general)
      depth.x *= motion.parallax
      depth.y *= motion.parallax
      if !item.scripts.isEmpty {
        scripts.append(
          ScriptLayer(
            layer, item: item, properties: properties, size: size, scale: scale, depth: depth))
      } else if depth != .zero {
        moving.append((layer, layer.position, depth))
      }
    }
    for light in lights { renderLight(light, in: root, size: size, scale: scale) }
    return moving
  }
}
