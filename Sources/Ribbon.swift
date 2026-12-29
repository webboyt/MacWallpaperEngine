import AppKit
import Metal
import simd

// Random initializers run at emission, never when redrawing an existing point.
struct RibbonStyle {
  let size: SIMD2<Float>
  let exponent: Float
  let first: SIMD3<Float>
  let last: SIMD3<Float>
  let alpha: SIMD2<Float>
  let fade: SIMD2<Float>
  let gain: Float
  let bloom: SIMD2<Float>
  let subdivisions: Int
  let capacity: Int
  let rate: Double

  init(
    settings: JSON, overrides: JSON, scale: CGFloat, gain: CGFloat, count: Int, rate: CGFloat,
    general: JSON? = nil, colour: Appearance.RGB? = nil
  ) {
    let initial = settings["initializer"] as? [JSON] ?? []
    func bounds(_ name: String, _ fallback: CGFloat) -> SIMD2<Float> {
      let range = initial.first { $0["name"] as? String == name }
      let high = number(range?["max"] ?? range?["min"], fallback, 0...4096)
      return SIMD2(Float(number(range?["min"], high, 0...4096)), Float(high))
    }
    let radius = initial.first { $0["name"] as? String == "sizerandom" }
    size = bounds("sizerandom", 12) * Float(scale * number(overrides["size"], 1, 0...10))
    exponent = Float(number(radius?["exponent"], 1, 0.01...10))
    let colors = initial.first { $0["name"] as? String == "colorrandom" }
    func rgb(_ raw: Any?) -> SIMD3<Float> {
      let c = vector(raw, [1, 1, 1])
      let divisor: CGFloat = c.prefix(3).contains { $0 > 1 } ? 255 : 1
      return SIMD3(Float(c[0] / divisor), Float(c[1] / divisor), Float(c[2] / divisor))
    }
    let tint = rgb(overrides["colorn"] ?? overrides["color"])
    let fixed = colour.map { SIMD3(Float($0.r), Float($0.g), Float($0.b)) }
    first = fixed ?? tint * rgb(colors?["min"] ?? colors?["max"])
    last = fixed ?? tint * rgb(colors?["max"] ?? colors?["min"])
    alpha = bounds("alpharandom", 1) * Float(number(overrides["alpha"], 1, 0...1))
    let op = (settings["operator"] as? [JSON])?.first { $0["name"] as? String == "alphafade" }
    fade = SIMD2(
      Float(number(op?["fadeintime"], 0, 0...1)),
      Float(number(op?["fadeouttime"], 1, 0...1)))
    self.gain = Float(gain * number(overrides["brightness"], 1, 0...8))
    let enabled = value(general?["bloom"]) as? Bool == true
    bloom = SIMD2(
      enabled ? Float(number(general?["bloomstrength"], 1, 0...3)) : 0,
      Float(number(general?["bloomthreshold"], 0.65, 0...1)))
    let rope = (settings["renderer"] as? [JSON])?.first { $0["name"] as? String == "rope" }
    subdivisions = Int(number(rope?["subdivision"], 4, 1...16))
    capacity = min(128, max(1, count))
    self.rate = min(512, max(0.01, Double(rate)))
  }

  func opacity(age: Float) -> Float {
    if age < fade.x { return age / fade.x }
    if age <= fade.y { return 1 }
    return max(0, (1 - age) / max(0.0001, 1 - fade.y))
  }
}

struct RibbonVertex {
  var positionUV: SIMD4<Float>
  var color: SIMD4<Float>
}

struct Ribbon {
  private struct Point {
    var xy: SIMD2<Float>
    var width: Float
    var color: SIMD4<Float>
    var time: Double
  }
  private var points = [Point]()
  let style: RibbonStyle
  let lifetime: Double
  private var nextEmission = 0.0
  private var previous: (xy: SIMD2<Float>, time: Double)?

  init(_ style: RibbonStyle, lifetime: Double) {
    self.style = style
    self.lifetime = lifetime
  }

  mutating func update(_ point: CGPoint?, time: Double) -> [RibbonVertex] {
    guard let point else {
      points.removeAll()
      previous = nil
      return []
    }
    points.removeAll { time - $0.time >= lifetime }
    let xy = SIMD2(Float(point.x), Float(point.y))
    let interval = 1 / style.rate
    if points.isEmpty {
      emit(xy, time: time)
      nextEmission = time + interval
    } else if points.last?.xy == xy {
      if points.count == 1 { points[0].time = time }
      // Never accumulate a backlog of particles at a stationary pointer.
      if nextEmission <= time { nextEmission = time + interval }
    } else if time >= nextEmission {
      // A fast emitter can run above the display tick rate. Resample short
      // strokes at the authored cadence, without bridging a long pause.
      if let previous, time > previous.time, time - previous.time < 0.1 {
        for _ in 0..<style.capacity {
          guard nextEmission <= time else { break }
          let t = Float((nextEmission - previous.time) / (time - previous.time))
          let pos = simd_mix(previous.xy, xy, SIMD2(repeating: max(0, t)))
          if pos != points.last?.xy { emit(pos, time: nextEmission) }
          nextEmission += interval
        }
        if nextEmission <= time { nextEmission = time + interval }
      } else {
        emit(xy, time: time)
        nextEmission = time + interval
      }
    }
    previous = (xy, time)
    return mesh(time: time)
  }

  private mutating func emit(_ xy: SIMD2<Float>, time: Double) {
    let width = simd_mix(style.size.x, style.size.y, pow(Float.random(in: 0...1), style.exponent))
    let rgb = simd_mix(style.first, style.last, SIMD3<Float>.random(in: 0...1))
    let alpha = simd_mix(style.alpha.x, style.alpha.y, Float.random(in: 0...1))
    points.append(
      Point(xy: xy, width: min(128, width), color: SIMD4(rgb, min(1, alpha)), time: time))
    if points.count > style.capacity { points.removeFirst() }
  }

  private func mesh(time: Double) -> [RibbonVertex] {
    guard points.count >= 2 else { return [] }
    var strip = [RibbonVertex]()
    let steps = style.subdivisions
    let segments = points.count - 1
    strip.reserveCapacity((segments * steps + 1) * 2)
    func tint(_ index: Int) -> SIMD4<Float> {
      let p = points[index]
      // Reconstruct a smooth colour gradient through nearby particles. Keep
      // opacity independent, especially at the beginning of the fade-in.
      let neighbors = points[max(0, index - 1)].color + points[min(index + 1, segments)].color
      var c = (2 * p.color + neighbors) * 0.25
      c.w = p.color.w * style.opacity(age: Float((time - p.time) / lifetime))
      return c
    }
    // Hermite form of a Catmull-Rom curve. Its tangent supplies a shared
    // normal at each join, so adjacent triangles have no seams or end caps.
    for i in 0..<segments {
      let a = points[i]
      let b = points[i + 1]
      let m = (b.xy - points[max(i - 1, 0)].xy) * 0.5
      let n = (points[min(i + 2, segments)].xy - a.xy) * 0.5
      let delta = b.xy - a.xy
      let q = 3 * delta - 2 * m - n
      let r = m + n - 2 * delta
      let from = tint(i)
      let to = tint(i + 1)
      for j in 0..<(i == segments - 1 ? steps + 1 : steps) {
        let t = Float(j) / Float(steps)
        let center = a.xy + t * (m + t * (q + t * r))
        var tangent = m + t * (2 * q + (3 * t) * r)
        if simd_length_squared(tangent) < 1e-6 { tangent = delta }
        let normal = SIMD2(-tangent.y, tangent.x) / max(0.001, simd_length(tangent))
        let radius = 0.5 * simd_mix(a.width, b.width, t)
        let color = simd_mix(from, to, SIMD4(repeating: t))
        let v = (Float(i) + t) / Float(segments)
        for side: Float in [-1, 1] {
          let p = center + normal * (radius * side)
          strip.append(RibbonVertex(positionUV: SIMD4(p.x, p.y, side, v), color: color))
        }
      }
    }
    return strip
  }
}

// Use the local particle image when present. A bell-shaped coverage profile
// substitutes for missing shared sprites, with gain applied before clipping.
private let ribbonSource = """
  #include <metal_stdlib>
  using namespace metal;
  struct Vertex { float4 xyuv, color; };
  struct Link { float4 pos [[position]]; float2 uv; float4 color; };
  vertex Link ropeVertex(const device Vertex *points [[buffer(0)]],
                         constant float2 &size [[buffer(1)]], uint id [[vertex_id]]) {
    Vertex v = points[id];
    return {float4(2*v.xyuv.xy/size-1,0,1), v.xyuv.zw, v.color};
  }
  fragment float4 ropePixel(Link p [[stage_in]], texture2d<float> sprite [[texture(0)]],
                           constant float4 &material [[buffer(0)]]) {
    constexpr sampler linear(coord::normalized,address::clamp_to_edge,filter::linear);
    float4 texel = is_null_texture(sprite) ? float4(exp(-6.0f*p.uv.x*p.uv.x))
      : sprite.sample(linear,float2(p.uv.x*0.5f+0.5f,p.uv.y));
    float alpha = saturate(texel.a*p.color.a);
    float3 emission = texel.rgb*p.color.rgb*material.x;
    float3 rgb = saturate(emission*p.color.a);
    if (material.y > 0) {
      // The trail is composited above the image bloom pass. Approximate its
      // local highlight from the emitted light, including the soft shoulders.
      float luma = dot(emission,float3(0.299f,0.587f,0.114f));
      float highlight = max(0.0f,luma-material.w);
      rgb = saturate(rgb + material.z*p.color.a*highlight/(1+highlight));
      return float4(rgb,max(rgb.r,max(rgb.g,rgb.b)));
    }
    return float4(min(rgb,alpha),alpha);
  }
  """

final class RibbonGPU: Sendable {
  static let shared = try? RibbonGPU()
  let gpu: EffectGPU
  private let pipeline: MTLRenderPipelineState
  private let additivePipeline: MTLRenderPipelineState

  private init() throws {
    guard let gpu = EffectGPU.shared else { throw Failure("Trail rendering requires Metal.") }
    self.gpu = gpu
    let library = try gpu.device.makeLibrary(source: ribbonSource, options: nil)
    let desc = MTLRenderPipelineDescriptor()
    desc.vertexFunction = library.makeFunction(name: "ropeVertex")
    desc.fragmentFunction = library.makeFunction(name: "ropePixel")
    let target = desc.colorAttachments[0]!
    target.pixelFormat = .bgra8Unorm
    target.isBlendingEnabled = true
    target.destinationRGBBlendFactor = .oneMinusSourceAlpha
    target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    pipeline = try gpu.device.makeRenderPipelineState(descriptor: desc)
    target.destinationRGBBlendFactor = .one
    target.destinationAlphaBlendFactor = .one
    additivePipeline = try gpu.device.makeRenderPipelineState(descriptor: desc)
  }

  func encode(
    _ strip: [RibbonVertex], size: SIMD2<Float>, material: SIMD4<Float>,
    sprite: MTLTexture?, output: MTLTexture, vertexBuffer: MTLBuffer? = nil
  ) -> MTLCommandBuffer? {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = output
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    pass.colorAttachments[0].storeAction = .store
    let length = strip.count * MemoryLayout<RibbonVertex>.stride
    guard !strip.isEmpty,
      let buffer = vertexBuffer
        ?? gpu.device.makeBuffer(length: length, options: .storageModeShared),
      buffer.length >= length,
      let command = gpu.queue.makeCommandBuffer(),
      let encoder = command.makeRenderCommandEncoder(descriptor: pass)
    else { return nil }
    strip.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: length) }
    var size = size
    var material = material
    encoder.setRenderPipelineState(material.y > 0 ? additivePipeline : pipeline)
    encoder.setVertexBuffer(buffer, offset: 0, index: 0)
    encoder.setVertexBytes(&size, length: 8, index: 1)
    encoder.setFragmentBytes(&material, length: 16, index: 0)
    encoder.setFragmentTexture(sprite, index: 0)
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: strip.count)
    encoder.endEncoding()
    return command
  }
}

// The sprite is fully uploaded during project loading and remains read-only.
struct RibbonMaterial: @unchecked Sendable {
  let renderer: RibbonGPU
  let sprite: MTLTexture?
  init?(_ image: CGImage?) {
    guard let renderer = RibbonGPU.shared else { return nil }
    self.renderer = renderer
    sprite = image.flatMap { renderer.gpu.upload($0) }
  }
}

@MainActor
final class RibbonSurface {
  private let layer = CAMetalLayer()
  private let material: RibbonMaterial
  private let params: SIMD4<Float>
  // Only the serial worker writes this buffer. A new submission is gated
  // on completion of the previous GPU command, including during pause.
  private struct VertexStorage: @unchecked Sendable {
    let buffer: MTLBuffer?
  }
  private let storage: VertexStorage
  private var ribbon: Ribbon
  private var busy = false
  private var stopped = false
  private static let worker = DispatchQueue(
    label: "local.macwallpaperengine.ribbon", qos: .userInitiated)

  init(
    in root: CALayer, material: RibbonMaterial, style: RibbonStyle, lifetime: Double, additive: Bool
  ) {
    self.material = material
    ribbon = Ribbon(style, lifetime: lifetime)
    // One in-flight command per surface; reuse only after its completion.
    let vertices = ((style.capacity - 1) * style.subdivisions + 1) * 2
    storage = VertexStorage(
      buffer: material.renderer.gpu.device.makeBuffer(
        length: vertices * MemoryLayout<RibbonVertex>.stride, options: .storageModeShared))
    params = SIMD4(style.gain, additive ? 1 : 0, style.bloom.x, style.bloom.y)
    layer.device = material.renderer.gpu.device
    layer.pixelFormat = .bgra8Unorm
    layer.frame = root.bounds
    let scale = min(2, 2560 / max(1, root.bounds.width, root.bounds.height))
    layer.drawableSize = CGSize(
      width: max(1, (root.bounds.width * scale).rounded()),
      height: max(1, (root.bounds.height * scale).rounded()))
    layer.maximumDrawableCount = 2
    layer.isOpaque = false
    if additive { layer.compositingFilter = CIFilter(name: "CIAdditionCompositing") }
    layer.isHidden = true
    root.addSublayer(layer)
  }

  func update(_ point: CGPoint?, time: Double) {
    guard !stopped else { return }
    let vertices = ribbon.update(point, time: time)
    if layer.isHidden != vertices.isEmpty { layer.isHidden = vertices.isEmpty }
    guard !busy, !vertices.isEmpty else { return }
    busy = true
    let source = DrawableSource(layer)
    let size = SIMD2(Float(layer.bounds.width), Float(layer.bounds.height))
    Self.worker.async { [weak self, material, params, storage] in
      guard let drawable = source.next(),
        let command = material.renderer.encode(
          vertices, size: size, material: params,
          sprite: material.sprite, output: drawable.texture, vertexBuffer: storage.buffer)
      else {
        DispatchQueue.main.async { [weak self] in self?.busy = false }
        return
      }
      command.present(drawable)
      command.addCompletedHandler { [weak self] buffer in
        let failed = buffer.status == .error
        DispatchQueue.main.async { [weak self] in
          self?.busy = false
          if failed { self?.stop() }
        }
      }
      command.commit()
    }
  }

  func stop() {
    stopped = true
    layer.removeFromSuperlayer()
  }
}
