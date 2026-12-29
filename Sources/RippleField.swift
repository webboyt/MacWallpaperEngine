import Metal

// A bounded grid of four travelling components (+x,+y,-x,-y). The input
// stroke adds outward pressure, then a second pass transports it and reflects
// it off the painted obstacles. Each display owns its own pair of grids.
private let rippleSource = """
  #include <metal_stdlib>
  using namespace metal;
  constexpr sampler grid(coord::normalized,filter::linear,address::clamp_to_edge);

  kernel void disturb(texture2d<float,access::read> previous [[texture(0)]],
                      texture2d<float,access::write> impulses [[texture(1)]],
                      constant float4 &stroke [[buffer(0)]], constant float4 &options [[buffer(1)]],
                      uint2 p [[thread_position_in_grid]]) {
    float2 size = float2(previous.get_width(),previous.get_height());
    float2 uv = (float2(p)+0.5f)/size;
    float4 force = options.w > 0 ? float4(0) : previous.read(p);
    float2 move = stroke.zw-stroke.xy;
    float distance = length(move);
    if (distance > 0) {
      float u = dot(uv-stroke.xy,move)/max(1e-9f,dot(move,move));
      if (distance < 0.1f || (u >= 0 && u <= 1)) {
        float2 d = (uv-stroke.xy-saturate(u)*move)*size/size.x;
        d *= 60 / max(0.001f,options.x);
        float amount = saturate(1-length(d))*distance*5000*options.y;
        force += max(float4(d,-d),0.0f)*amount;
      }
    }
    impulses.write(force,p);
  }

  kernel void propagate(texture2d<float> impulses [[texture(0)]],
                        texture2d<float,access::write> next [[texture(1)]],
                        texture2d<float> mask [[texture(2)]],
                        constant float4 &params [[buffer(0)]],uint2 p [[thread_position_in_grid]]) {
    float2 size = float2(impulses.get_width(),impulses.get_height());
    float2 uv = (float2(p)+0.5f)/size;
    if (!is_null_texture(mask) && mask.sample(grid,uv).r >= 0.5f) {
      next.write(float4(0),p);
      return;
    }
    float2 stepUV = params.x/size;
    float2 diagonal = float2(stepUV.x,-stepUV.y);
    float4 nw = impulses.sample(grid,uv-stepUV), se = impulses.sample(grid,uv+stepUV);
    float4 ne = impulses.sample(grid,uv+diagonal), sw = impulses.sample(grid,uv-diagonal);
    float4 flow = 0;
    bool4 bounce = false;
    for (int k=0;k<4;++k) {
      float2 axis = k%2 == 0 ? float2(1,0) : float2(0,1);
      float2 offset = axis*stepUV*1.61f*(k<2 ? 1 : -1);
      float4 sides = k==0 ? max(nw,sw) : k==1 ? max(nw,ne) : k==2 ? max(ne,se) : max(sw,se);
      float4 incoming = max(sides,impulses.sample(grid,uv-offset));
      incoming[(k+2)%4] = 0;
      flow += incoming;
      if (params.z > 0) {
        float2 ahead = uv+offset;
        bounce[k] = any(ahead<0) || any(ahead>1)
          || (!is_null_texture(mask) && mask.sample(grid,ahead).r >= 0.5f);
      }
    }
    flow = select(flow,flow.zwxy,bounce.zwxy);
    next.write(flow/3-params.y,p);
  }
  """

struct RippleKernels: Sendable {
  let disturb: MTLComputePipelineState
  let propagate: MTLComputePipelineState

  init(_ device: MTLDevice) throws {
    let library = try device.makeLibrary(source: rippleSource, options: nil)
    guard let input = library.makeFunction(name: "disturb"),
      let output = library.makeFunction(name: "propagate")
    else { throw Failure("Missing ripple kernel.") }
    disturb = try device.makeComputePipelineState(function: input)
    propagate = try device.makeComputePipelineState(function: output)
  }
}

// Mutable state is accessed only by the serial effect worker, with one command
// in flight per surface. It is never stored in the shared scene description.
final class RippleField: @unchecked Sendable {
  private let kernels: RippleKernels
  private let mask: MTLTexture?
  private let impulses: MTLTexture
  let texture: MTLTexture
  private let options: SIMD4<Float>
  private var previous: SIMD2<Float>?
  private var lastTime: Float?
  private var stepsLeft = 0
  var activeTexture: MTLTexture? { stepsLeft == 0 ? nil : texture }

  init?(gpu: EffectGPU, aspect: Float, mask: MTLTexture?, options: SIMD4<Float>) {
    guard let kernels = gpu.ripples else { return nil }
    self.kernels = kernels
    self.options = options
    self.mask = mask
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm,
      width: max(1, Int((256 * min(aspect, 1)).rounded())),
      height: max(1, Int((256 / max(aspect, 1)).rounded())), mipmapped: false)
    desc.storageMode = .private
    desc.usage = [.shaderRead, .shaderWrite]
    guard let a = gpu.device.makeTexture(descriptor: desc),
      let b = gpu.device.makeTexture(descriptor: desc)
    else { return nil }
    texture = a
    impulses = b
  }

  func advance(
    _ command: MTLCommandBuffer, time: Float, cursor: SIMD2<Float>?,
    idleSample: Float? = nil
  ) -> Bool {
    let prior = idleSample ?? lastTime
    let dt = time - (prior ?? time)
    let reset = prior == nil || !dt.isFinite || dt < 0 || dt > 0.2
    let end = cursor ?? .zero
    let start = reset || cursor == nil ? end : previous ?? end
    // Each UNorm propagation step reduces the maximum by at least 1/255.
    // Once the grid is clear, neither pass nor the full-screen sample is needed.
    let clear = reset || stepsLeft == 0
    let moving = start != end && dt > 0
    if clear && !moving {
      stepsLeft = 0
      previous = cursor
      lastTime = time
      return true
    }
    // Keep the grid stable without dropping elapsed time at 15 FPS. Split
    // longer intervals into at most four steps and render the layer once.
    let count = min(4, max(1, Int(ceil(dt / 0.05))))
    var from = start
    for i in 1...count {
      let to = i == count ? end : start + (end - start) * (Float(i) / Float(count))
      guard
        encodeStep(
          command, stroke: SIMD4(from.x, from.y, to.x, to.y),
          seconds: dt / Float(count), clear: i == 1 && clear)
      else { return false }
      from = to
    }
    stepsLeft = moving ? 256 : max(0, stepsLeft - count)
    lastTime = time
    previous = cursor
    return true
  }

  private func encodeStep(
    _ command: MTLCommandBuffer, stroke: SIMD4<Float>, seconds: Float, clear: Bool
  ) -> Bool {
    var stroke = stroke
    var apply = SIMD4(options.x, seconds, 0, clear ? 1 : 0)
    var move = SIMD4(
      100 * seconds * options.y, max(1.001, 75 * seconds * options.z) / 255, options.w, 0)
    let grid = MTLSize(width: texture.width, height: texture.height, depth: 1)
    let group = MTLSize(width: 8, height: 8, depth: 1)
    guard let input = command.makeComputeCommandEncoder() else { return false }
    input.setComputePipelineState(kernels.disturb)
    input.setTexture(texture, index: 0)
    input.setTexture(impulses, index: 1)
    input.setBytes(&stroke, length: 16, index: 0)
    input.setBytes(&apply, length: 16, index: 1)
    input.dispatchThreads(grid, threadsPerThreadgroup: group)
    input.endEncoding()
    guard let step = command.makeComputeCommandEncoder() else { return false }
    step.setComputePipelineState(kernels.propagate)
    step.setTexture(impulses, index: 0)
    step.setTexture(texture, index: 1)
    step.setTexture(mask, index: 2)
    step.setBytes(&move, length: 16, index: 0)
    step.dispatchThreads(grid, threadsPerThreadgroup: group)
    step.endEncoding()
    return true
  }
}
