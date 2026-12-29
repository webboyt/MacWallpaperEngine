import Accelerate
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
  let slot: Int
  let mask: String?
  let detail: String?
  let reactive: Bool
  let frequencies: ClosedRange<Int>?
  let parameters: [SIMD4<Float>]

  init?(_ effect: JSON, assets: Assets? = nil, slot: Int = 0) {
    guard value(effect["visible"]) as? Bool != false,
      let file = effect["file"] as? String
    else { return nil }
    let path = file.lowercased().replacingOccurrences(of: "\\", with: "/").split(separator: "/")
    guard path.count == 3, path[0] == "effects", path[2] == "effect.json",
      let kind = Self.builtins[String(path[1])]
    else { return nil }
    self.kind = kind
    self.slot = slot
    name = String(path[1])
    let passes = effect["passes"] as? [JSON] ?? []
    reactive = passes.contains {
      number(($0["combos"] as? JSON)?["AUDIOPROCESSING"], 0) != 0
    }
    var constants: JSON = [:]
    var masks = [String]()
    var detailTexture: String?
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
        if ((kind == .water || kind == .foliage) && slot == 2) || (kind == .pulse && slot == 1) {
          detailTexture = "materials/\(texture).tex"
          continue
        }
        if kind == .cursorRipple && slot == 1 {
          // The simulation's force mask marks obstacles in white. Ordinary
          // image and water masks instead mark the affected area in white.
          forceMask = texture
          continue
        }
        if ![.water, .foliage, .iris, .pulse, .cursorRipple].contains(kind),
          texture.hasPrefix("effects/") || texture.hasPrefix("util/")
        {
          continue
        }
        if slot == 0 && textures.dropFirst().contains(where: { $0 != nil }) { continue }
        masks.append(texture)
      }
    }
    let texture = forceMask ?? masks.first
    mask = texture.map { "materials/\($0).tex" }
    detail =
      detailTexture
      ?? (kind == .foliage || (kind == .pulse && !reactive)
        ? "materials/util/noise.tex" : nil)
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
    if kind == .pulse && reactive {
      let low = min(15, max(0, Int(scalar("frequencymin", 0))))
      frequencies = low...min(15, max(low, Int(scalar("frequencymax", 1))))
    } else {
      frequencies = nil
    }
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
    var flags: Float = forceMask == nil ? 0 : 1
    if kind == .pulse {
      let bounds = reactive ? pair("audiobounds", SIMD2(0.5, 1)) : pair("bounds", SIMD2(0, 1))
      params[0].y = scalar("amount", scalar("strength", scalar("alpha", 1)))
      params[0].z = scalar("speed", 3)
      params[2] = SIMD4(
        bounds.x, bounds.y, scalar(reactive ? "audioexponent" : "power", 1), reactive ? 1 : 0)
      let low = vector(constants["tintlow"], [1, 1, 1])
      params[3] = SIMD4(Float(low[0]), Float(low[1]), Float(low[2]), scalar("phase", 0))
      params[1].w = scalar("noiseamount", 0)
      let combos = passes.first?["combos"] as? JSON
      flags =
        (number(combos?["PULSECOLOR"], 1) == 0 ? 0 : 1)
        + (number(combos?["PULSEALPHA"], 0) == 0 ? 0 : 2)
    }
    if kind == .water {
      params[0].y = scalar("ripplestrength", scalar("strength", scalar("amount", 0.1)))
      params[0].z = scalar("animationspeed", scalar("speed", 0.15))
    }
    if kind == .foliage {
      params[0].y = scalar("strength", 0.4)
      params[0].z = scalar("speeduv", scalar("speed", 5))
      params[1].y = scalar("power", 1)
      params[1].w = scalar("ratio", 0.3)
      params[2].z = scalar("scale", 0.05)
      params[3].w = scalar("phase", 0.5)
    }
    if kind == .iris {
      params[0].z = scalar("speed", 1)
      params[1].y = scalar("rough", 0.2)
      params[1].z = scalar("noiseamount", 0.5)
    }
    if kind == .cursorRipple {
      params[1].y = scalar("ripplespeed", 1)
      params[1].z = scalar("rippledecay", 1)
      let reflection = passes.compactMap { ($0["combos"] as? JSON)?["REFLECTION"] }.first
      params[1].w = number(reflection, 1) == 0 ? 0 : 1
    }
    let response =
      reactive ? scalar("audioamount", 1) : kind == .pulse ? scalar("noisespeed", 0.5) : 0
    params.append(SIMD4(response, 0, 0, flags))
    parameters = params
  }
}

// UVs are top-left relative. Combine the inverse warps before sampling the original
// premultiplied image, so each animated layer needs only one output surface.
private let effectSource = """
  #include <metal_stdlib>
  using namespace metal;
  float2 turn(float2 v, float radians) {
    return v*cos(radians) + float2(-v.y,v.x)*sin(radians);
  }
  float2 gaze(float tick) {
    return sin(1.9f*tick) + sin(2.5f*tick+float2(1,2));
  }
  float sway(float phase, float time, float4 rates, float power) {
    float4 terms = sin(phase+time*rates);
    return dot(sign(terms),pow(abs(terms),float4(power)));
  }
  // Smooth, repeatable value noise for scenes without the shared noise map.
  float fallbackNoise(float2 uv) {
    float2 pos = fract(uv)*32;
    float2 base = floor(pos);
    float2 t = smoothstep(0.0f,1.0f,fract(pos));
    float4 x = fmod(base.x+float4(0,1,0,1),32.0f);
    float4 y = fmod(base.y+float4(0,0,1,1),32.0f);
    float4 corners = fract(sin(x*12.9898f+y*78.233f)*43758.5453f);
    float2 rows = mix(corners.xz,corners.yw,t.x);
    return mix(rows.x,rows.y,t.y);
  }
  kernel void animate(texture2d<float> src [[texture(0)]],
                      texture2d<float, access::write> dst [[texture(1)]],
                      array<texture2d<float>, \(SceneEffect.limit)> masks [[texture(2)]],
                      array<texture2d<float>, \(SceneEffect.limit)> normals [[texture(\(2 + SceneEffect.limit))]],
                      texture2d<float> field [[texture(\(2 + SceneEffect.limit*2))]],
                      constant float4 *params [[buffer(0)]],
                      constant float4 &frame [[buffer(1)]],
                      constant float4 *touches [[buffer(2)]],
                      uint2 p [[thread_position_in_grid]]) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr sampler repeatSampler(coord::normalized, address::repeat, filter::linear);
    float2 uv = (float2(p) + 0.5f) / float2(dst.get_width(), dst.get_height());
    float3 light = 1.0f;
    float opacity = 1.0f;
    float3 glow = float3(0);
    float2 ripple = float2(0);
    for (int i = int(frame.y) - 1; i >= 0; --i) {
      float4 a = params[i*5], b = params[i*5+1], c = params[i*5+2], d = params[i*5+3];
      if (a.x == 0) continue;
      float audio = saturate(frame.w * params[i*5+4].x);
      float2 map = a.w > 0 ? masks[i].sample(linearSampler, uv).rg : float2(1);
      float weight = map.r, amp = clamp(a.y, -3.0f, 3.0f), t = frame.x*a.z*6.283185f + d.w;
      amp *= 1 + audio;
      float2 axis = float2(cos(b.x), sin(b.x)), q = uv - c.xy;
      float2 warped = uv;
      switch (int(a.x)) {
        case \(SceneEffect.Kind.foliage.rawValue): {
          if (weight == 0) break;
          float2 vertical = float2(-axis.y,axis.x);
          float ratio = clamp(frame.z*b.w,0.05f,20.0f);
          float2 direction = float2(dot(axis,float2(1/ratio,ratio)),dot(vertical,float2(1/ratio,ratio)));
          float noise = params[i*5+4].z > 0 ? normals[i].sample(repeatSampler,uv*c.z).g : fallbackNoise(uv*c.z);
          float phase = (6.283185f*noise + 10*dot(uv,axis)+5*dot(uv,vertical))*d.w;
          float power = clamp(b.y,0.001f,4.0f);
          float2 motion = float2(
            sway(phase,frame.x*a.z,float4(1,-0.16161616f,1.0f/120,-1.0f/5040),power),
            sway(phase+0.4f,frame.x*a.z,float4(-0.5f,1.0f/24,-1.0f/720,1.0f/40320),power));
          warped += direction*motion*amp*amp*0.005f;
          break;
        }
        case \(SceneEffect.Kind.iris.rawValue): {
          if (weight == 0) break;
          float clock = frame.x*a.z+d.w;
          float transition = 0.5f-0.5f*cos(fract(clock)*3.14159265f);
          float blend = smoothstep(1-clamp(b.y,0.001f,1.0f),1.0f,transition);
          float2 look = mix(gaze(floor(clock)),gaze(floor(clock)+1),blend);
          look += b.z*float2(sin(clock),cos(clock));
          warped += look*c.zw*0.001f;
          break;
        }
        case \(SceneEffect.Kind.cursorRipple.rawValue):
          if (!is_null_texture(field)) {
            float4 pressure = field.sample(linearSampler,uv);
            float4 energy = pressure*pressure;
            warped -= (energy.xy-energy.zw)*0.1f*params[i*5+4].y;
            weight = 1;
          }
          break;
        case \(SceneEffect.Kind.pulse.rawValue): {
          float4 options = params[i*5+4];
          float input = c.w > 0 ? options.z : 0.5f + 0.5f*sin(frame.x*a.z+d.w);
          float value = smoothstep(c.x,max(c.x+0.0001f,c.y),input);
          if (c.w == 0) {
            value *= a.y;
            if (b.w != 0) {
              float2 pos = frame.x*options.x/float2(12,36);
              value += b.w*(options.z > 0 ? normals[i].sample(repeatSampler,pos).r : fallbackNoise(pos));
            }
          }
          float pulse = pow(max(0.0f,value),clamp(c.z,0.001f,4.0f)) * (c.w > 0 ? options.x : 1);
          if (int(options.w) & 1) light *= mix(float3(1), d.rgb + pulse*b.rgb, weight);
          if (int(options.w) & 2) opacity *= mix(1.0f,saturate(pulse),weight);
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
            if (weight == 0) break;
            float2 scroll = float2(axis.y,axis.x)*b.z*b.z*frame.x;
            float2 drift = turn(float2(a.z*a.z*frame.x),params[i*5+4].w);
            float2 tile = float2(frame.z,b.w)*c.z;
            float3 n = normals[i].sample(repeatSampler,(uv+scroll+drift)*tile).rgb*2-1;
            n.xy += normals[i].sample(repeatSampler,(uv*1.333f+scroll-drift)*tile).rg*2-1;
            warped += n.xy * (amp*amp/max(0.0001f,length(n)));
          } else {
            float2 delta = float2(sin(v.y*42+t+sin(v.x*17-t)),cos(v.x*31-t+sin(v.y*37+t)));
            warped += 0.025f*amp*turn(delta,params[i*5+4].w);
          }
          break;
        }
        case \(SceneEffect.Kind.waves.rawValue): {
          float phase = dot(uv,axis)*clamp(1.0f/max(abs(c.z),0.001f),12.0f,240.0f)-t;
          warped += axis*amp*0.035f*sin(phase);
          break;
        }
        case \(SceneEffect.Kind.flow.rawValue): {
          float2 flow = a.w > 0 ? turn(map*2-1,params[i*5+4].w) : axis;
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
      if (is_null_texture(field) && params[i*5+4].y != 0 && touches[0].z < 1.0f) {
        bool explicitRipple = int(a.x) == \(SceneEffect.Kind.cursorRipple.rawValue);
        bool forceMask = explicitRipple && params[i*5+4].w > 0;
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
    dst.write(opacity*float4(clamp(color.rgb*light+glow*color.a,0.0f,color.a),color.a),p);
  }
  """

final class EffectGPU: Sendable {
  static let shared = try? EffectGPU()
  let device: MTLDevice
  let queue: MTLCommandQueue
  let pipeline: MTLComputePipelineState
  let ripples: RippleKernels?

  init() throws {
    guard let gpu = MTLCreateSystemDefaultDevice(), let queue = gpu.makeCommandQueue(),
      let kernel = try gpu.makeLibrary(source: effectSource, options: nil).makeFunction(
        name: "animate")
    else { throw Failure("Scene effects require Metal.") }
    device = gpu
    self.queue = queue
    pipeline = try gpu.makeComputePipelineState(function: kernel)
    ripples = try? RippleKernels(gpu)
  }

  func upload(_ image: CGImage, redOnly: Bool = false) -> MTLTexture? {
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
      pixelFormat: redOnly ? .r8Unorm : .rgba8Unorm,
      width: w, height: h, mipmapped: false)
    desc.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: desc) else { return nil }
    let region = MTLRegionMake2D(0, 0, w, h)
    defer { withExtendedLifetime(context) {} }
    if redOnly {
      // Extract after colour conversion and premultiplication to preserve
      // exactly what the shader would have sampled from the RGBA texture.
      var input = vImage_Buffer(data: pixels, height: UInt(h), width: UInt(w), rowBytes: w * 4)
      var red = vImage_Buffer()
      guard vImageBuffer_Init(&red, UInt(h), UInt(w), 8, 0) == kvImageNoError else { return nil }
      defer { free(red.data) }
      guard vImageExtractChannel_ARGB8888(&input, &red, 0, 0) == kvImageNoError else { return nil }
      texture.replace(
        region: region, mipmapLevel: 0, withBytes: red.data, bytesPerRow: red.rowBytes)
    } else {
      texture.replace(region: region, mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
    }
    return texture
  }
}

// Scoped to a single scene load. Never share mutable targets or simulations.
final class EffectTextures {
  private var images = [ObjectIdentifier: (CGImage, MTLTexture)]()
  private var maps = [String: (texture: MTLTexture, bytes: Int)]()

  func source(_ image: CGImage, gpu: EffectGPU) -> MTLTexture? {
    let id = ObjectIdentifier(image)
    if let saved = images[id] { return saved.1 }
    guard let texture = gpu.upload(image) else { return nil }
    return texture
  }

  func retain(_ image: CGImage, texture: MTLTexture) {
    images[ObjectIdentifier(image)] = (image, texture)
  }

  func map(_ path: String, assets: Assets, gpu: EffectGPU, redOnly: Bool, limit: Int, budget: Int)
    -> (texture: MTLTexture, bytes: Int)?
  {
    let key = "\(limit):\(redOnly):\(path)"
    if let saved = maps[key] { return saved.bytes <= budget ? saved : nil }
    return autoreleasepool {
      guard let image = try? Texture(assets.read(path, limit: limit)).images.first else {
        return nil
      }
      let bytes = image.width * image.height * 4
      guard bytes <= budget, let texture = gpu.upload(image, redOnly: redOnly) else { return nil }
      maps[key] = (texture, bytes)
      return (texture, bytes)
    }
  }
}

// Textures are fully uploaded before publication and are read-only on every render queue.
struct EffectStack: @unchecked Sendable {
  struct Control: Identifiable, Sendable {
    let id: String
    let kind: SceneEffect.Kind
    let reactive: Bool
    let mapped: Bool
    let layer: Int
    var title: String {
      switch kind {
      case .cursorRipple: return "Cursor ripples"
      case .iris: return "Eye movement"
      case .foliage: return "Foliage sway"
      case .rays: return "Light shafts"
      default: return String(describing: kind).capitalized
      }
    }
  }
  private(set) var controls = [Control]()
  let gpu: EffectGPU
  private let source: MTLTexture
  private let masks: [MTLTexture]
  private let normals: [MTLTexture]
  private var parameters: [SIMD4<Float>]
  private let pulseBands: [Int: ClosedRange<Int>]
  var interactive: Bool { rippleInterval != nil }
  private(set) var rippleInterval: Float?
  // At most one second of wake at the shortest sample interval (90 ms).
  static let historyLimit = 11
  var animated: Bool { continuous || interactive }
  private(set) var continuous = false
  private(set) var reactive = false
  let bytes: Int
  private let puppet: PuppetRenderer?

  init?(
    _ object: JSON, image: CGImage, assets: Assets, budget: Int = 256 << 20, general: JSON? = nil,
    puppet path: String? = nil, layer: Int = 0, textures: EffectTextures = EffectTextures()
  ) {
    let definitions = object["effects"] as? [JSON] ?? []
    // An explicit pointer pass, even if disabled, owns the interaction switch.
    let explicitRipple = definitions.contains {
      ($0["file"] as? String)?.lowercased().replacingOccurrences(of: "\\", with: "/")
        == "effects/cursorripple/effect.json"
    }
    var effects = Array(
      definitions.enumerated().lazy.compactMap {
        SceneEffect($0.element, assets: assets, slot: $0.offset)
      }.prefix(SceneEffect.limit))
    if value(general?["bloom"]) as? Bool == true {
      let constants: JSON = [
        "strength": number(general?["bloomstrength"], 1),
        "threshold": number(general?["bloomthreshold"], 0.65),
        "color": general?["bloomtint"] ?? "1 1 1",
      ]
      if let bloom = SceneEffect(
        [
          "file": "effects/bloom/effect.json",
          "passes": [["constantshadervalues": constants]],
        ], slot: -1)
      {
        effects.append(bloom)
      }
    }
    var used = image.width * image.height * 4
    guard !effects.isEmpty || path != nil, used <= budget, let gpu = EffectGPU.shared,
      let source = textures.source(image, gpu: gpu)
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
    var pulseBands = [Int: ClosedRange<Int>]()
    for effect in effects.prefix(SceneEffect.limit) {
      if let path = effect.mask {
        guard
          let mask = textures.map(
            path, assets: assets, gpu: gpu, redOnly: effect.kind != .flow,
            limit: 64 << 20, budget: budget - used)
        else { continue }
        used += mask.bytes
        masks.append(mask.texture)
      } else {
        masks.append(source)
      }
      params += effect.parameters
      if let range = effect.frequencies { pulseBands[params.count - 1] = range }
      if let path = effect.detail,
        let normal = textures.map(
          path, assets: assets, gpu: gpu, redOnly: false,
          limit: 16 << 20, budget: budget - used)
      {
        used += normal.bytes
        normals.append(normal.texture)
        params[params.count - 1].z = 1
      } else {
        normals.append(source)
      }
      controls.append(
        Control(
          id: "\(layer):\(effect.slot):\(effect.name)", kind: effect.kind,
          reactive: effect.reactive, mapped: params[params.count - 1].z > 0, layer: layer))
      if effect.kind == .cursorRipple {
        params[params.count - 1].y = min(2, max(0, effect.parameters[0].y))
      } else if !explicitRipple && [.water, .waves, .flow].contains(effect.kind) {
        params[params.count - 1].y = 1
      }
    }
    guard !params.isEmpty || renderer != nil else { return nil }
    textures.retain(image, texture: source)
    self.gpu = gpu
    self.source = source
    self.masks = masks
    self.normals = normals
    parameters = params
    self.pulseBands = pulseBands
    bytes = used
    updateActivity()
  }

  private mutating func updateActivity() {
    continuous = puppet != nil
    reactive = false
    rippleInterval = nil
    for (index, control) in controls.enumerated() {
      let i = index * 5
      guard parameters[i].x != 0 else { continue }
      let kind = control.kind
      reactive = reactive || control.reactive
      if parameters[i + 4].y > 0 { rippleInterval = kind == .cursorRipple ? 0.09 : 0.15 }
      if [.bloom, .rays, .cursorRipple].contains(kind) || (kind == .pulse && control.reactive) {
        continue
      }
      let noise = kind == .pulse && parameters[i + 1].w != 0 && parameters[i + 4].x != 0
      if noise || parameters[i].z != 0 || (kind == .water && parameters[i + 1].z != 0) {
        continuous = true
      }
    }
  }

  // Copy only the uniforms. The original stack and all project textures remain
  // unchanged, so resetting or dragging a slider never compounds adjustments.
  func adjusted(_ motion: Appearance.Motion) -> Self {
    guard !motion.effects.isEmpty else { return self }
    var result = self
    for (index, control) in controls.enumerated() {
      guard let edit = motion.effects[control.id] else { continue }
      let i = index * 5
      guard edit.enabled else {
        result.parameters[i].x = 0
        continue
      }
      let strength = Float(edit.strength)
      let speed = Float(edit.speed)
      let angle = Float(edit.direction) * .pi / 180
      switch control.kind {
      case .cursorRipple:
        result.parameters[i + 4].y *= strength
        result.parameters[i + 1].y *= speed
        result.parameters[i + 1].z *= Float(edit.decay)
        result.parameters[i + 2].z *= Float(edit.size)
      case .bloom, .rays:
        result.parameters[i].y *= strength
        result.parameters[i + 1].w = min(1, max(0, parameters[i + 1].w + Float(edit.threshold)))
      case .iris:
        result.parameters[i + 2].z *= strength
        result.parameters[i + 2].w *= strength
        result.parameters[i].z *= speed
      case .pulse where control.reactive:
        result.parameters[i + 4].x *= strength
      case .spin, .transform:
        result.parameters[i + 1].y += angle
        result.parameters[i].z *= speed
      default:
        let squared = control.kind == .foliage || (control.kind == .water && control.mapped)
        result.parameters[i].y *= squared ? sqrt(strength) : strength
        result.parameters[i].z *= control.kind == .water && control.mapped ? sqrt(speed) : speed
        if control.kind == .water {
          result.parameters[i + 1].z *= control.mapped ? sqrt(speed) : speed
        }
        if [.water, .waves, .flow, .foliage, .scroll].contains(control.kind) {
          result.parameters[i + 1].x += angle
        }
        if control.kind == .water || control.kind == .flow { result.parameters[i + 4].w = angle }
        if control.kind == .pulse { result.parameters[i + 4].x *= speed }
      }
    }
    result.updateActivity()
    return result
  }

  func makeField() -> RippleField? {
    let indices = masks.indices.filter {
      Int(parameters[$0 * 5].x) == SceneEffect.Kind.cursorRipple.rawValue
    }
    guard indices.count == 1, let index = indices.first, rippleInterval != nil else { return nil }
    let i = index * 5
    let mask = parameters[i].w != 0
    // Legacy forward coverage masks retain the stateless wake fallback.
    guard !mask || parameters[i + 4].w > 0 else { return nil }
    let options = parameters[i + 1]
    return RippleField(
      gpu: gpu, aspect: Float(source.width) / Float(source.height),
      mask: mask ? masks[index] : nil,
      options: SIMD4(
        max(0, parameters[i + 2].z),
        max(0, options.y), max(0, options.z), options.w))
  }

  func encode(
    to output: MTLTexture, time: Float, touch: SIMD4<Float>, level: Float = 0,
    cursor: SIMD2<Float>? = nil, history: [SIMD4<Float>] = [], field: RippleField? = nil,
    bands: SIMD16<Float>? = nil, idleSample: Float? = nil
  )
    -> MTLCommandBuffer?
  {
    guard let command = gpu.queue.makeCommandBuffer() else { return nil }
    if let puppet {
      return puppet.encode(command, source: source, target: output, time: time) ? command : nil
    }
    if let field, !field.advance(command, time: time, cursor: cursor, idleSample: idleSample) {
      return nil
    }
    guard let encoder = command.makeComputeCommandEncoder()
    else { return nil }
    encoder.setComputePipelineState(gpu.pipeline)
    encoder.setTexture(source, index: 0)
    encoder.setTexture(output, index: 1)
    encoder.setTexture(field?.activeTexture, index: 2 + SceneEffect.limit * 2)
    for i in 0..<SceneEffect.limit {
      encoder.setTexture(i < masks.count ? masks[i] : source, index: i + 2)
      encoder.setTexture(i < normals.count ? normals[i] : source, index: i + 2 + SceneEffect.limit)
    }
    var uniforms = parameters
    for (index, range) in pulseBands {
      uniforms[index].z =
        bands.map { spectrum in
          range.reduce(Float.zero) { $0 + spectrum[$1] } / Float(range.count)
        } ?? level
    }
    uniforms.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
    var frame = SIMD4(time, Float(masks.count), Float(output.width) / Float(output.height), level)
    encoder.setBytes(&frame, length: 16, index: 1)
    if history.isEmpty || field != nil {
      var single = field == nil ? touch : SIMD4(0, 0, 2, 0)
      single.w = 0
      encoder.setBytes(&single, length: 16, index: 2)
    } else {
      var touches = [touch] + history.prefix(Self.historyLimit)
      touches[0].w = Float(touches.count - 1)
      touches.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
    }
    encoder.dispatchThreads(
      MTLSize(width: output.width, height: output.height, depth: 1),
      threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    encoder.endEncoding()
    return command
  }
}

// The render queue may only acquire drawables. All layer mutations stay on the main actor.
struct DrawableSource: @unchecked Sendable {
  private let layer: CAMetalLayer
  init(_ layer: CAMetalLayer) { self.layer = layer }
  func next() -> CAMetalDrawable? { layer.nextDrawable() }
}

// One drawable at a time per layer. Never wait for a drawable on AppKit's thread.
@MainActor
final class EffectSurface {
  private let original: EffectStack
  private var stack: EffectStack
  private var field: RippleField?
  private var revision = 0
  private let surface = CAMetalLayer()
  private let fallback: CGImage
  private var settling = false
  private var idleSample: Float?
  private var lastUV: CGPoint?
  private var ripple = SIMD4<Float>(0, 0, -2, 0)
  private var previousRipples = [SIMD4<Float>]()
  private var lastMouse: CGPoint?
  private var busy = false
  private var stopped = false
  private var rendered = false
  private var lastLevels = SceneAudio.Levels()
  private static let worker = DispatchQueue(
    label: "local.macwallpaperengine.effects", qos: .userInitiated)

  var reactive: Bool { stack.reactive }
  func needsFrames(audio: Bool) -> Bool {
    !stopped
      && (!rendered || stack.animated || (stack.reactive && (audio || lastLevels != .init())))
  }

  init(_ stack: EffectStack, parent: CALayer, image: CGImage, motion: Appearance.Motion = .init()) {
    original = stack
    self.stack = stack.adjusted(motion)
    field = self.stack.makeField()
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

  func update(_ motion: Appearance.Motion, from previous: Appearance.Motion) {
    let changed = original.controls.filter { motion.effects[$0.id] != previous.effects[$0.id] }
    guard !changed.isEmpty else { return }
    stack = original.adjusted(motion)
    if changed.contains(where: { $0.kind == .cursorRipple }) {
      field = stack.makeField()
      previousRipples.removeAll()
      ripple.z = -2
      lastMouse = nil
      lastUV = nil
      settling = false
      idleSample = nil
    }
    revision += 1
    rendered = false
  }

  func draw(mouse: CGPoint?, root: CALayer, levels: SceneAudio.Levels = .init(), time: Float = 0) {
    guard !busy, !stopped, !rendered || stack.animated || (stack.reactive && lastLevels != levels)
    else { return }
    let uv = (stack.interactive ? mouse : nil).flatMap {
      Desktop.normalized(surface.convert($0, from: root), in: surface.bounds)
    }
    if field != nil && uv != lastUV { settling = true }
    if field == nil, let interval = stack.rippleInterval {
      if let mouse, let uv, let previous = lastMouse {
        if time - ripple.z >= interval, hypot(mouse.x - previous.x, mouse.y - previous.y) >= 4 {
          previousRipples.insert(ripple, at: 0)
          if previousRipples.count > EffectStack.historyLimit { previousRipples.removeLast() }
          ripple = SIMD4(Float(uv.x), Float(1 - uv.y), time, 0)
          settling = true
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
    if rendered && !stack.continuous && !settling && (!stack.reactive || lastLevels == levels) {
      idleSample = time
      return
    }
    let history = previousRipples.prefix { time - $0.z < 1 }.map {
      SIMD4($0.x, $0.y, time - $0.z, 0)
    }
    let cursor = uv.map { SIMD2(Float($0.x), Float(1 - $0.y)) }
    busy = true
    let source = DrawableSource(surface)
    Self.worker.async { [weak self, source, stack, field, revision, idleSample] in
      guard let drawable = source.next(),
        let command = stack.encode(
          to: drawable.texture, time: time, touch: touch, level: levels.overall, cursor: cursor,
          history: history, field: field, bands: levels.bands, idleSample: idleSample)
      else {
        DispatchQueue.main.async { [weak self] in self?.busy = false }
        return
      }
      let active = field == nil ? touch.z < 1 : field?.activeTexture != nil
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
          guard self.revision == revision else { return }
          self.settling = active
          self.lastUV = uv
          self.idleSample = nil
          self.rendered = true
          self.lastLevels = levels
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
