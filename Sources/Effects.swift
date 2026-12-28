import AppKit
import Metal
import QuartzCore

// Only translate known built-in effects. Never compile shader code from a project.
struct SceneEffect {
  enum Kind: Int {
    case water = 1
    case waves, flow, swing, breathe, fire, shake, spin, scroll, transform, distort
    case pulse, bloom, rays, cursorRipple, iris, foliage
  }
  static let limit = 8
  private static let builtins: [String: Kind] = [
    "waterripple": .water, "watermouse": .water, "waterripples": .water, "water": .water,
    "waterwaves": .waves, "waterflow": .flow, "swing": .swing, "hair": .swing,
    "breathe": .breathe, "breathing": .breathe, "fire": .fire, "flame": .fire,
    "shake": .shake, "spin": .spin, "scroll": .scroll, "texturescroll": .scroll,
    "transform": .transform, "distortion": .distort, "distort": .distort,
    "pulse": .pulse, "bloom": .bloom, "godrays": .rays, "lightshafts": .rays,
    "cursorripple": .cursorRipple, "iris": .iris,
    "foliagesway": .foliage,
  ]
  let name: String
  let kind: Kind
  let mask: String?
  let normal: String?
  let reactive: Bool
  let parameters: [SIMD4<Float>]

  init?(_ effect: JSON, assets: Assets? = nil) {
    guard value(effect["visible"]) as? Bool != false,
      let file = effect["file"] as? String
    else { return nil }
    let path = file.lowercased().replacingOccurrences(of: "\\", with: "/").split(separator: "/")
    guard path.count == 3, path[0] == "effects", path[2] == "effect.json",
      let kind = Self.builtins[String(path[1])]
    else { return nil }
    self.kind = kind
    name = String(path[1])
    let passes = effect["passes"] as? [JSON] ?? []
    reactive = passes.contains {
      number(($0["combos"] as? JSON)?["AUDIOPROCESSING"], 0) != 0
    }
    var constants: JSON = [:]
    var masks = [String]()
    var waterNormal: String?
    var forceMask: String?
    for pass in passes {
      for (key, raw) in pass["constantshadervalues"] as? JSON ?? [:] {
        let key = key.lowercased().replacingOccurrences(of: "ui_editor_properties_", with: "")
          .replacingOccurrences(of: "_", with: "")
        constants[key] = value(raw)
      }
      var textures = (pass["textures"] as? [Any] ?? []).map {
        $0 as? String ?? ($0 as? JSON)?["name"] as? String
      }
      // Some water passes put the tiling normal first. Only reverse the
      // default bindings when the two TEX addressing modes disambiguate them.
      if kind == .water, let assets, textures.count > 2,
        let first = textures[1], let second = textures[2],
        (try? Texture.clampsUVs("materials/\(second).tex", in: assets)) == true,
        (try? Texture.clampsUVs("materials/\(first).tex", in: assets)) == false
      {
        textures.swapAt(1, 2)
      }
      for (slot, raw) in textures.enumerated() {
        guard let texture = raw, !texture.isEmpty, !texture.hasPrefix("_rt_")
        else { continue }
        if kind == .water && slot == 2 {
          waterNormal = "materials/\(texture).tex"
          continue
        }
        guard !texture.hasPrefix("effects/"), !texture.hasPrefix("util/") else { continue }
        if kind == .cursorRipple && slot == 1 {
          // The simulation's force mask marks obstacles in white. Ordinary
          // image and water masks instead mark the affected area in white.
          forceMask = texture
          continue
        }
        masks.append(texture)
      }
    }
    let texture = forceMask ?? masks.first { $0.contains("masks/") } ?? masks.first
    mask = texture.map { "materials/\($0).tex" }
    normal = waterNormal
    if kind == .iris && mask == nil { return nil }
    func scalar(_ key: String, _ fallback: Float) -> Float {
      let number =
        (constants[key] as? NSNumber)?.floatValue
        ?? (constants[key] as? String).flatMap { Float($0) }
      guard let number, number.isFinite else { return fallback }
      return max(-100, min(100, number))
    }
    func pair(_ key: String, _ fallback: SIMD2<Float>) -> SIMD2<Float> {
      if constants[key] is NSNumber { return SIMD2(repeating: scalar(key, fallback.x)) }
      if let text = constants[key] as? String {
        let xy = text.split(whereSeparator: \.isWhitespace).prefix(2).compactMap { Float($0) }
        if xy.count == 2 && xy.allSatisfy({ abs($0) < 100 }) { return SIMD2(xy[0], xy[1]) }
      }
      return fallback
    }
    let strength = scalar(
      "strength", scalar("ripplestrength", scalar("amount", kind == .cursorRipple ? 1 : 0.25)))
    let speed = scalar("speed", scalar("animationspeed", kind == .transform ? 0 : 0.35))
    let direction = scalar("direction", scalar("scrolldirection", 0))
    let center = pair("center", SIMD2(repeating: 0.5))
    let scale = pair("scale", SIMD2(repeating: scalar("ripplescale", 1)))
    let offset = pair("offset", .zero)
    // Five float4s per effect: type/intensity/timing/mask, rotation and scrolling,
    // center and scale, offset and phase, then audio/ripple gain/normal/force mask.
    var params: [SIMD4<Float>] = [
      SIMD4(Float(kind.rawValue), strength, speed, mask == nil ? 0 : 1),
      SIMD4(direction, scalar("angle", 0), scalar("scrollspeed", 0), scalar("ratio", 1)),
      SIMD4(center.x, center.y, scale.x, scale.y),
      SIMD4(offset.x, offset.y, scalar("phasescale", 1), scalar("phase", 0)),
    ]
    if kind == .pulse || kind == .bloom || kind == .rays {
      let tint = vector(constants["tinthigh"] ?? constants["color"], [1, 1, 1])
      params[0].y = scalar("strength", scalar("alpha", kind == .pulse ? 0.5 : 1))
      params[1] = SIMD4(Float(tint[0]), Float(tint[1]), Float(tint[2]), scalar("threshold", 0.65))
    }
    if kind == .foliage {
      params[0].z = scalar("speeduv", speed)
      params[1].y = scalar("power", 1)
    }
    if kind == .cursorRipple {
      params[1].y = scalar("ripplespeed", 1)
      params[1].z = scalar("rippledecay", 1)
    }
    params.append(SIMD4(reactive ? scalar("audioamount", 1) : 0, 0, 0, forceMask == nil ? 0 : 1))
    parameters = params
  }
}

// UVs are top-left relative. Combine the inverse warps before sampling the original
// premultiplied image, so each animated layer needs only one output surface.
private let effectSource = """
  #include <metal_stdlib>
  using namespace metal;
  kernel void animate(texture2d<float> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      array<texture2d<float>, \(SceneEffect.limit)> masks [[texture(2)]],
                      array<texture2d<float>, \(SceneEffect.limit)> normals [[texture(\(2 + SceneEffect.limit))]],
                      constant float4 *params [[buffer(0)]],
                      constant float4 &frame [[buffer(1)]],
                      constant float4 *touches [[buffer(2)]],
                      constant float2 &cursor [[buffer(3)]],
                      uint2 p [[thread_position_in_grid]]) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr sampler repeatSampler(coord::normalized, address::repeat, filter::linear);
    float2 uv = (float2(p) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float light = 1.0f;
    float3 glow = float3(0);
    float2 ripple = float2(0);
    for (int i = int(frame.y) - 1; i >= 0; --i) {
      float4 a = params[i*5], b = params[i*5+1], c = params[i*5+2], d = params[i*5+3];
      float audio = saturate(frame.w * params[i*5+4].x);
      float2 map = a.w > 0 ? masks[i].sample(linearSampler, uv).rg : float2(1);
      float weight = map.r, amp = clamp(a.y, -3.0f, 3.0f), t = frame.x*a.z*6.283185f + d.w;
      amp *= 1 + audio;
      float2 axis = float2(cos(b.x), sin(b.x)), q = uv - c.xy;
      float2 warped = uv;
      switch (int(a.x)) {
        case \(SceneEffect.Kind.foliage.rawValue): {
          // Vary the phase across the mask, with displacement perpendicular
          // to the scroll direction. Keep the transparent edges anchored.
          float2 field = uv * float2(frame.z,b.w) / max(0.01f,abs(c.z));
          float phase = dot(field,axis)+d.w+frame.x*a.z;
          float sway = sin(phase) + 0.35f*sin(1.83f*phase+field.y);
          weight = pow(saturate(weight),clamp(b.y,0.1f,4.0f));
          warped += float2(-axis.y/frame.z,axis.x)*amp*0.009f*sway;
          break;
        }
        case \(SceneEffect.Kind.iris.rawValue):
          warped -= (cursor-0.5f)*clamp(c.zw,-2.0f,2.0f)*0.02f;
          break;
        case \(SceneEffect.Kind.cursorRipple.rawValue):
          break;
        case \(SceneEffect.Kind.pulse.rawValue): {
          float pulse = params[i*5+4].x != 0 ? audio : 0.5f + 0.5f*sin(t);
          glow += weight*amp*pulse*b.rgb*0.5f;
          break;
        }
        case \(SceneEffect.Kind.bloom.rawValue):
        case \(SceneEffect.Kind.rays.rawValue): {
          float3 sum = 0;
          for (int j=0; j<12; ++j) {
            float angle = float(j)*2.39996f;
            float2 delta = int(a.x) == \(SceneEffect.Kind.rays.rawValue)
              ? -q*float(j)*0.035f : float2(cos(angle)/frame.z,sin(angle))*sqrt(float(j))*0.003f;
            sum += max(src.sample(linearSampler,uv+delta).rgb-b.w,0.0f);
          }
          glow += weight*amp*sum*b.rgb/12;
          break;
        }
        case \(SceneEffect.Kind.water.rawValue): {
          float2 v = (uv - axis * frame.x * b.z) * float2(1, b.w) * max(abs(c.z), 0.1f);
          if (params[i*5+4].z > 0) {
            float2 flow = axis * frame.x * a.z;
            float2 n1 = normals[i].sample(repeatSampler,v+flow).rg;
            float2 n2 = normals[i].sample(repeatSampler,v*1.37f-flow).rg;
            warped += (n1+n2-1)*amp*0.085f/float2(frame.z,1);
          } else {
            warped += 0.025f*amp*float2(sin(v.y*42+t+sin(v.x*17-t)),cos(v.x*31-t+sin(v.y*37+t)));
          }
          break;
        }
        case \(SceneEffect.Kind.waves.rawValue): {
          float phase = dot(uv,axis)*clamp(1.0f/max(abs(c.z),0.001f),12.0f,240.0f)-t;
          warped += axis*amp*0.035f*sin(phase);
          break;
        }
        case \(SceneEffect.Kind.flow.rawValue): {
          float2 flow = a.w > 0 ? map*2-1 : axis;
          weight = 1;
          warped += flow*amp*0.025f*sin(t+dot(uv,axis)*d.z*6);
          break;
        }
        case \(SceneEffect.Kind.swing.rawValue):
          warped.x += amp*0.08f*uv.y*(sin(t+uv.y*3)+0.3f*sin(2*t+uv.x*5));
          break;
        case \(SceneEffect.Kind.breathe.rawValue):
          warped -= q*amp*0.06f*sin(t)*exp(-dot(q,q)*7);
          break;
        case \(SceneEffect.Kind.fire.rawValue): {
          float flicker = sin(uv.y*28+3*t+sin(uv.x*29+t))+0.45f*sin(uv.y*57+5*t);
          warped += float2(flicker, sin(uv.x*37+4*t))*amp*0.04f*(1-uv.y);
          light *= 1+weight*amp*0.32f*flicker;
          break;
        }
        case \(SceneEffect.Kind.shake.rawValue):
          warped += amp*0.045f*float2(sin(3*t+uv.y*8),cos(t*2.7f+uv.x*6));
          break;
        case \(SceneEffect.Kind.spin.rawValue):
        case \(SceneEffect.Kind.transform.rawValue): {
          float angle = -b.y-t;
          float2 r = q-d.xy;
          float2 scale = select(c.zw, float2(1), abs(c.zw)<0.0001f);
          warped = c.xy + float2(r.x*cos(angle)-r.y*sin(angle),r.x*sin(angle)+r.y*cos(angle))/scale;
          break;
        }
        case \(SceneEffect.Kind.scroll.rawValue):
          warped = fract(uv-axis*frame.x*a.z-d.xy);
          break;
        case \(SceneEffect.Kind.distort.rawValue):
          warped += amp*0.045f*sin(uv.yx*18+t+cos(uv.xy*11-t));
          break;
      }
      if (params[i*5+4].y != 0 && touches[0].z < 1.0f) {
        bool explicitRipple = int(a.x) == \(SceneEffect.Kind.cursorRipple.rawValue);
        bool forceMask = params[i*5+4].w > 0;
        bool flowMask = int(a.x) == \(SceneEffect.Kind.flow.rawValue) && a.w > 0;
        float coverage = forceMask ? 1-weight : weight;
        if (flowMask) coverage = saturate(length(map*2-1)*8);
        float speed = explicitRipple ? clamp(b.y,0.0f,4.0f) : 1;
        float decay = explicitRipple ? clamp(b.z,0.1f,4.0f) : 1;
        float2 aspect = float2(frame.z,1);
        float2 wake = 0;
        float total = 0;
        for (int j = 0; coverage > 0 && j <= int(touches[0].w); ++j) {
          float3 touch = touches[j].xyz;
          if (touch.z >= 1.0f) break;
          // Sweep between recent samples so a fast stroke leaves a connected
          // wake. Do not connect separate strokes across a pause.
          if (explicitRipple && j < int(touches[0].w)) {
            float3 older = touches[j+1].xyz;
            float2 span = (older.xy-touch.xy)*aspect;
            if (older.z-touch.z <= 0.15f) {
              float u = dot((uv-touch.xy)*aspect,span)/max(dot(span,span),1e-6f);
              touch = mix(touch,older,saturate(u));
            }
          }
          float2 delta = (uv-touch.xy)*aspect;
          float r = length(delta), wave = r-touch.z*0.22f*speed;
          // Authored cursor effects displace a broad band of reflections.
          // Water-only layers get a lighter, narrower fallback.
          wave *= explicitRipple ? 1/max(0.1f,abs(c.z)) : 2.0f;
          if (abs(wave) > 0.2f) continue;
          float2 origin = a.w > 0 ? masks[i].sample(linearSampler,touch.xy).rg : float2(1);
          float activity = forceMask ? 1-origin.r : origin.r;
          if (flowMask) activity = saturate(length(origin*2-1)*8);
          float envelope = activity*exp(-wave*wave*250);
          wake += delta/max(r,0.012f)*envelope*sin(wave*48)*pow(saturate(1-touch.z),decay);
          total += envelope;
        }
        // Blend nearby wave fronts, then keep overlapping passes from
        // multiplying the displacement.
        float gain = params[i*5+4].y * (explicitRipple ? 0.06f : 0.009f);
        float2 offset = wake*gain*coverage/max(1.0f,total)/aspect;
        if (dot(offset,offset) > dot(ripple,ripple)) ripple = offset;
      }
      uv = mix(uv, warped, weight);
    }
    float4 color = src.sample(linearSampler, uv+ripple);
    dst.write(float4(clamp(color.rgb*light+glow*color.a,0.0f,color.a),color.a),p);
  }
  """

final class EffectGPU: Sendable {
  static let shared = try? EffectGPU()
  let device: MTLDevice
  let queue: MTLCommandQueue
  let pipeline: MTLComputePipelineState

  init() throws {
    guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
      let kernel = try gpu.makeLibrary(source: effectSource, options: nil).makeFunction(
        name: "animate")
    else { throw Failure("Scene effects require Metal.") }
    device = gpu
    self.queue = queue
    pipeline = try gpu.makeComputePipelineState(function: kernel)
  }

  func upload(_ image: CGImage) -> MTLTexture? {
    // Keep normalized mask and pointer coordinates intact on large scene images.
    // Fit within the existing per-upload limits without dropping every interaction.
    let width = Double(image.width)
    let height = Double(image.height)
    let scale = min(1, 8192 / max(width, height), sqrt(16_777_216 / (width * height)))
    let w = max(1, Int(width * scale))
    let h = max(1, Int(height * scale))
    guard
      let context = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8,
        bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let pixels = context.data
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm,
      width: w, height: h, mipmapped: false)
    desc.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: desc) else { return nil }
    texture.replace(
      region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
    return texture
  }
}

// Textures are fully uploaded before publication and are read-only on every render queue.
struct EffectStack: @unchecked Sendable {
  let gpu: EffectGPU
  private let source: MTLTexture
  private let masks: [MTLTexture]
  private let normals: [MTLTexture]
  private let parameters: [SIMD4<Float>]
  let interactive: Bool
  let rippleInterval: Float?
  // At most one second of wake at the shortest sample interval (90 ms).
  static let historyLimit = 11
  let animated: Bool
  let reactive: Bool
  let bytes: Int
  private let puppet: PuppetRenderer?

  init?(
    _ object: JSON, image: CGImage, assets: Assets, budget: Int = 256 << 20, general: JSON? = nil,
    puppet path: String? = nil
  ) {
    let definitions = object["effects"] as? [JSON] ?? []
    // An explicit pointer pass, even if disabled, owns the interaction switch.
    let explicitRipple = definitions.contains {
      ($0["file"] as? String)?.lowercased().replacingOccurrences(of: "\\", with: "/")
        == "effects/cursorripple/effect.json"
    }
    var effects = Array(
      definitions.lazy.compactMap { SceneEffect($0, assets: assets) }.prefix(SceneEffect.limit))
    if value(general?["bloom"]) as? Bool == true {
      let constants: JSON = [
        "strength": number(general?["bloomstrength"], 1),
        "threshold": number(general?["bloomthreshold"], 0.65),
      ]
      if let bloom = SceneEffect([
        "file": "effects/bloom/effect.json",
        "passes": [["constantshadervalues": constants]],
      ]) {
        effects.append(bloom)
      }
    }
    var used = image.width * image.height * 4
    guard !effects.isEmpty || path != nil, used <= budget, let gpu = EffectGPU.shared,
      let source = gpu.upload(image)
    else { return nil }
    let dims = vector(object["size"], [CGFloat(image.width), CGFloat(image.height)])
    let renderer = path.flatMap { Puppet.load($0, object: object, assets: assets) }.flatMap {
      PuppetRenderer(
        $0, gpu: gpu,
        size: SIMD2(
          Float(dims[0] > 0 ? dims[0] : CGFloat(image.width)),
          Float(dims[1] > 0 ? dims[1] : CGFloat(image.height))))
    }
    puppet = renderer
    if renderer != nil { effects.removeAll() }
    var masks = [MTLTexture]()
    var normals = [MTLTexture]()
    var params = [SIMD4<Float>]()
    var tracksIris = false
    var rippleInterval: Float?
    var animated = false
    var reactive = false
    for effect in effects.prefix(SceneEffect.limit) {
      if let path = effect.mask {
        guard let mask = try? Texture(assets.read(path, limit: 64 << 20)).images.first,
          mask.width * mask.height * 4 <= budget - used,
          let texture = gpu.upload(mask)
        else { continue }
        used += mask.width * mask.height * 4
        masks.append(texture)
      } else {
        masks.append(source)
      }
      params += effect.parameters
      if let path = effect.normal,
        let normal = try? Texture(assets.read(path, limit: 16 << 20)).images.first,
        normal.width * normal.height * 4 <= budget - used, let texture = gpu.upload(normal)
      {
        used += normal.width * normal.height * 4
        normals.append(texture)
        params[params.count - 1].z = 1
      } else {
        normals.append(source)
      }
      reactive = reactive || effect.reactive
      if effect.parameters[0].z != 0 && ![.bloom, .rays].contains(effect.kind)
        && !(effect.kind == .pulse && effect.reactive)
      {
        animated = true
      }
      if effect.kind == .cursorRipple {
        params[params.count - 1].y = min(2, max(0, effect.parameters[0].y))
        if params[params.count - 1].y > 0 { rippleInterval = 0.09 }
      } else if !explicitRipple && [.water, .waves, .flow].contains(effect.kind) {
        params[params.count - 1].y = 1
        rippleInterval = 0.15
      } else if effect.kind == .iris {
        tracksIris = true
      }
    }
    guard !params.isEmpty || renderer != nil else { return nil }
    self.gpu = gpu
    self.source = source
    self.masks = masks
    self.normals = normals
    parameters = params
    self.rippleInterval = rippleInterval
    interactive = tracksIris || rippleInterval != nil
    self.reactive = reactive
    self.animated = animated || interactive || renderer != nil
    bytes = used
  }

  func encode(
    to output: MTLTexture, time: Float, touch: SIMD4<Float>, level: Float = 0,
    cursor: SIMD2<Float> = SIMD2(repeating: 0.5), history: [SIMD4<Float>] = []
  )
    -> MTLCommandBuffer?
  {
    guard let command = gpu.queue.makeCommandBuffer() else { return nil }
    if let puppet {
      return puppet.encode(command, source: source, target: output, time: time) ? command : nil
    }
    guard let encoder = command.makeComputeCommandEncoder()
    else { return nil }
    encoder.setComputePipelineState(gpu.pipeline)
    encoder.setTexture(source, index: 0)
    encoder.setTexture(output, index: 1)
    for i in 0..<SceneEffect.limit {
      encoder.setTexture(i < masks.count ? masks[i] : source, index: i + 2)
      encoder.setTexture(i < normals.count ? normals[i] : source, index: i + 2 + SceneEffect.limit)
    }
    parameters.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
    var frame = SIMD4(time, Float(masks.count), Float(output.width) / Float(output.height), level)
    var touches = [touch] + history.prefix(Self.historyLimit)
    touches[0].w = Float(touches.count - 1)
    encoder.setBytes(&frame, length: 16, index: 1)
    touches.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
    var cursor = cursor
    encoder.setBytes(&cursor, length: 8, index: 3)
    encoder.dispatchThreads(
      MTLSize(width: output.width, height: output.height, depth: 1),
      threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    encoder.endEncoding()
    return command
  }
}

// The render queue may only acquire drawables. All layer mutations stay on the main actor.
private struct DrawableSource: @unchecked Sendable {
  private let layer: CAMetalLayer
  init(_ layer: CAMetalLayer) { self.layer = layer }
  func next() -> CAMetalDrawable? { layer.nextDrawable() }
}

// One drawable at a time per layer. Never wait for a drawable on AppKit's thread.
@MainActor
final class EffectSurface {
  private let stack: EffectStack
  private let surface = CAMetalLayer()
  private let fallback: CGImage
  private let start = CACurrentMediaTime()
  private var ripple = SIMD4<Float>(0, 0, -2, 0)
  private var previousRipples = [SIMD4<Float>]()
  private var lastMouse: CGPoint?
  private var busy = false
  private var stopped = false
  private var rendered = false
  private var lastLevel: Float = 0
  private static let worker = DispatchQueue(
    label: "local.macwallpaperengine.effects", qos: .userInitiated)

  init(_ stack: EffectStack, parent: CALayer, image: CGImage) {
    self.stack = stack
    fallback = image
    surface.device = stack.gpu.device
    surface.pixelFormat = .bgra8Unorm
    surface.framebufferOnly = false
    surface.isOpaque = false
    surface.frame = parent.bounds
    let size = parent.bounds.size
    let scale = min(1, 2560 / max(1, size.width, size.height))
    surface.drawableSize = CGSize(
      width: max(1, (size.width * scale).rounded()),
      height: max(1, (size.height * scale).rounded()))
    surface.maximumDrawableCount = 2
    parent.addSublayer(surface)
  }

  func draw(mouse: CGPoint?, root: CALayer, level: Float = 0) {
    guard !busy, !stopped, !rendered || stack.animated || (stack.reactive && lastLevel != level)
    else { return }
    let time = Float(CACurrentMediaTime() - start)
    let uv = mouse.flatMap {
      Desktop.normalized(surface.convert($0, from: root), in: surface.bounds)
    }
    if let interval = stack.rippleInterval {
      if let mouse, let uv, let previous = lastMouse {
        if time - ripple.z >= interval, hypot(mouse.x - previous.x, mouse.y - previous.y) >= 4 {
          previousRipples.insert(ripple, at: 0)
          if previousRipples.count > EffectStack.historyLimit { previousRipples.removeLast() }
          ripple = SIMD4(Float(uv.x), Float(1 - uv.y), time, 0)
          lastMouse = mouse
        }
      } else {
        lastMouse = uv == nil ? nil : mouse
        if uv == nil {
          previousRipples.removeAll()
          ripple.z = -2
        }
      }
    }
    let touch = SIMD4(ripple.x, ripple.y, time - ripple.z, 0)
    let history = previousRipples.prefix { time - $0.z < 1 }.map {
      SIMD4($0.x, $0.y, time - $0.z, 0)
    }
    let cursor = SIMD2(Float(uv?.x ?? 0.5), Float(1 - (uv?.y ?? 0.5)))
    busy = true
    let source = DrawableSource(surface)
    Self.worker.async { [weak self, source, stack] in
      guard let drawable = source.next(),
        let command = stack.encode(
          to: drawable.texture, time: time, touch: touch, level: level, cursor: cursor,
          history: history)
      else {
        DispatchQueue.main.async { [weak self] in self?.busy = false }
        return
      }
      command.present(drawable)
      command.addCompletedHandler { [weak self] buffer in
        let failed = buffer.status == .error
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.stopped else { return }
          self.busy = false
          if failed {
            self.stop()
            return
          }
          self.rendered = true
          self.lastLevel = level
          if self.surface.superlayer?.contents != nil {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.surface.superlayer?.contents = nil
            CATransaction.commit()
          }
        }
      }
      command.commit()
    }
  }

  func stop() {
    stopped = true
    surface.superlayer?.contents = fallback
    surface.removeFromSuperlayer()
  }
}
