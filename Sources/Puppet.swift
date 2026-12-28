import Metal
import simd

// Little-endian MDLV mesh, MDLS bind pose and MDLA sample tracks. Each section
// has its own absolute end offset; never scan arbitrary bytes for section tags.
private struct ModelReader {
  let data: Data
  var offset = 0
  var end: Int
  init(_ data: Data) {
    self.data = data
    end = data.count
  }
  func check(_ condition: Bool) throws {
    if !condition { throw Failure("Invalid or unsupported puppet model.") }
  }
  mutating func skip(_ bytes: Int) throws {
    try check(bytes >= 0 && bytes <= end - offset)
    offset += bytes
  }
  mutating func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
    let start = offset
    try skip(MemoryLayout<T>.size)
    return data.withUnsafeBytes {
      T(littleEndian: $0.loadUnaligned(fromByteOffset: start, as: type))
    }
  }
  mutating func int() throws -> Int { Int(try read(UInt32.self)) }
  mutating func float() throws -> Float {
    let f = Float(bitPattern: try read(UInt32.self))
    try check(abs(f) < 1e7)
    return f
  }
  mutating func text() throws -> String {
    guard let tail = data[offset..<min(end, offset + 65536)].firstIndex(of: 0)
    else { throw Failure("Truncated model string.") }
    defer { offset = tail + 1 }
    return String(decoding: data[offset..<tail], as: UTF8.self)
  }
  mutating func vec3() throws -> SIMD3<Float> { try SIMD3(float(), float(), float()) }
  mutating func vec4() throws -> SIMD4<Float> { try SIMD4(float(), float(), float(), float()) }
}

struct Puppet {
  struct Vertex {
    let positionUV: SIMD4<Float>
    let bones: SIMD4<UInt32>
    let weights: SIMD4<Float>
  }
  struct Bone {
    let parent: Int
    let local: simd_float4x4
    let inverseBind: simd_float4x4
  }
  struct Pose {
    let position: SIMD3<Float>
    let rotation: simd_quatf
    let scale: SIMD3<Float>
    func interpolate(_ other: Pose, _ weight: Float) -> simd_float4x4 {
      let q = simd_slerp(rotation, other.rotation, weight)
      var m = simd_float4x4(q)
      let s = scale + (other.scale - scale) * weight
      m.columns.0 *= s.x
      m.columns.1 *= s.y
      m.columns.2 *= s.z
      m.columns.3 = SIMD4(position + (other.position - position) * weight, 1)
      return m
    }
  }
  let vertices: [Vertex]
  let indices: [UInt32]
  let bones: [Bone]
  let tracks: [[Pose]]
  let frames: Int
  let fps: Float
  let mode: String
  let blend: Float

  static func load(_ path: String, object: JSON, assets: Assets) -> Puppet? {
    guard let layers = object["animationlayers"] as? [JSON],
      let layer = layers.first(where: {
        value($0["visible"]) as? Bool != false && number($0["blend"], 1) > 0
      }),
      let bytes = try? assets.read(path, limit: 16 << 20)
    else { return nil }
    return try? Puppet(bytes, layer: layer)
  }

  init(_ data: Data, layer: JSON) throws {
    var r = ModelReader(data)
    let tag = try r.text()
    guard tag.hasPrefix("MDLV"), let version = Int(tag.dropFirst(4)), (13...23).contains(version)
    else { throw Failure("Unsupported MDLV version.") }
    let legacy = try r.int()
    let materials = try r.int()
    let meshes = try r.int()
    try r.check(materials <= 32 && meshes == 1)
    for _ in 0..<materials { _ = try r.text() }
    let flags = try r.int()
    if flags & 2 != 0 { try r.skip(4) }
    if version >= 17 { try r.skip(24) }
    let format = version >= 15 ? try r.int() : legacy
    try r.check(format == 0x180000f || format == 0x1800009)
    let stride = format == 0x180000f ? 80 : 52
    let bytes = try r.int()
    try r.check(bytes % stride == 0 && (3...65536).contains(bytes / stride))
    var mesh = [Vertex]()
    for _ in 0..<(bytes / stride) {
      let xyz = try r.vec3()
      try r.skip(stride - 52)
      var ids = try SIMD4(
        r.read(UInt32.self), r.read(UInt32.self), r.read(UInt32.self), r.read(UInt32.self))
      let weights = try r.vec4()
      let total = weights.sum()
      try r.check(weights.min() >= 0 && total > 0.001)
      for j in 0..<4 where weights[j] == 0 { ids[j] = 0 }
      let uv = try SIMD4(xyz.x, xyz.y, r.float(), r.float())
      mesh.append(Vertex(positionUV: uv, bones: ids, weights: weights / total))
    }
    let indexBytes = try r.int()
    let width = flags & 1 == 0 ? 2 : 4
    try r.check(indexBytes % (width * 3) == 0 && (3...393216).contains(indexBytes / width))
    var triangles = [UInt32]()
    for _ in 0..<(indexBytes / width) {
      let index = width == 2 ? UInt32(try r.read(UInt16.self)) : try r.read(UInt32.self)
      try r.check(index < mesh.count)
      triangles.append(index)
    }
    vertices = mesh
    indices = triangles
    if version >= 21 {
      if try r.read(UInt8.self) != 0 {
        try r.skip(4)
        let size = try r.int()
        try r.skip(size)
      }
      if try r.read(UInt8.self) != 0 {
        let size = try r.int()
        try r.skip(size)
      }
    }
    if version >= 23 {
      let groups = try r.int()
      try r.check(groups == 0)
    }
    var skeleton = [Bone]()
    let clip = (value(layer["animation"]) as? NSNumber)?.uint64Value ?? 0
    for _ in 0..<32 {
      let section = try r.text()
      let end = try r.int()
      try r.check(end > r.offset && end <= data.count)
      r.end = end
      if section.hasPrefix("MDLS") {
        let count = try r.int()
        try r.check(skeleton.isEmpty && (1...128).contains(count))
        try r.check(mesh.allSatisfy { $0.bones.max() < count })
        var bind = [simd_float4x4]()
        for i in 0..<count {
          _ = try r.text()
          try r.skip(4)
          let parent = try r.int()
          let size = try r.int()
          try r.check((parent == UInt32.max || parent < i) && size == 64)
          let local = try simd_float4x4(columns: (r.vec4(), r.vec4(), r.vec4(), r.vec4()))
          _ = try r.text()
          let world = parent < i ? bind[parent] * local : local
          try r.check(world.determinant.isFinite && abs(world.determinant) > 1e-10)
          bind.append(world)
          skeleton.append(Bone(parent: parent, local: local, inverseBind: world.inverse))
        }
      } else if section.hasPrefix("MDLA") {
        let clips = try r.int()
        try r.check(!skeleton.isEmpty && (1...256).contains(clips))
        for _ in 0..<clips {
          let id = try r.read(UInt64.self)
          _ = try r.text()
          let playback = try r.text()
          let frequency = try r.float()
          let length = try r.int()
          let clipFlags = try r.int()
          let count = try r.int()
          try r.check(
            count == skeleton.count && (1...10000).contains(length)
              && count * (length + 1) <= 200000 && frequency > 0 && frequency <= 240)
          var samples = [[Pose]]()
          for _ in 0..<count {
            let disabled = try r.int() & 1 != 0
            let size = try r.int()
            try r.check(size == (length + 1) * 36)
            var poses = [Pose]()
            if disabled || id != clip {
              try r.skip(size)
            } else {
              for _ in 0...length {
                let p = try r.vec3()
                let a = try r.vec3()
                let s = try r.vec3()
                let q =
                  simd_quatf(angle: a.z, axis: [0, 0, 1]) * simd_quatf(angle: a.y, axis: [0, 1, 0])
                  * simd_quatf(angle: a.x, axis: [1, 0, 0])
                poses.append(Pose(position: p, rotation: q, scale: s))
              }
            }
            samples.append(poses)
          }
          if id == clip {
            tracks = samples
            bones = skeleton
            mode = playback
            frames = length
            fps = frequency * Float(number(layer["rate"], 1, -10...10))
            blend = Float(number(layer["blend"], 1, 0...1))
            return
          }
          // Newer clip trailers include variable-width IK and morph tracks.
          try r.check(section == "MDLA0001")
          if clipFlags & 1 != 0 { try r.skip(18) }
          let events = try r.int()
          try r.check(events <= 4096)
          for _ in 0..<events {
            try r.skip(4)
            _ = try r.text()
          }
        }
      }
      r.offset = end
      r.end = data.count
    }
    throw Failure("Missing puppet clip.")
  }

  func palette(_ time: Float) -> [simd_float4x4] {
    let end = Float(frames)
    let t = abs(time * fps)
    var f = t.truncatingRemainder(dividingBy: end)
    if mode == "single" { f = min(t, end) }
    if mode == "mirror" { f = end - abs(t.truncatingRemainder(dividingBy: end * 2) - end) }
    if fps < 0 { f = end - f }
    let i = min(Int(f), frames - 1)
    var worlds = [simd_float4x4]()
    for (j, bone) in bones.enumerated() {
      var local = bone.local
      if !tracks[j].isEmpty {
        let pose = tracks[j][i].interpolate(tracks[j][i + 1], f - Float(i))
        local = local * (1 - blend) + pose * blend
      }
      worlds.append(bone.parent < j ? worlds[bone.parent] * local : local)
    }
    return zip(worlds, bones).map { $0 * $1.inverseBind }
  }
}

struct PuppetRenderer {
  private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 xyuv; uint4 ids; float4 weights; };
    struct Output { float4 clip [[position]]; float2 uv; };
    vertex Output skin(uint id [[vertex_id]], device const Vertex *mesh [[buffer(0)]],
        constant float4x4 *bones [[buffer(1)]], constant float2 &size [[buffer(2)]]) {
      Vertex v = mesh[id];
      float4 p = float4(v.xyuv.xy,0,1), result = 0;
      for (uint i=0;i<4;i++) result += (bones[v.ids[i]]*p)*v.weights[i];
      return {float4(result.xy*2/size,0,1),v.xyuv.zw};
    }
    fragment float4 paint(Output in [[stage_in]], texture2d<float> image [[texture(0)]]) {
      constexpr sampler s(filter::linear,address::clamp_to_edge);
      return image.sample(s,in.uv);
    }
    """
  private let rig: Puppet
  private let pipeline: MTLRenderPipelineState
  private let vertices: MTLBuffer
  private let indices: MTLBuffer
  private let size: SIMD2<Float>

  init?(_ rig: Puppet, gpu: EffectGPU, size: SIMD2<Float>) {
    guard let lib = try? gpu.device.makeLibrary(source: Self.shader, options: nil) else {
      return nil
    }
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = lib.makeFunction(name: "skin")
    descriptor.fragmentFunction = lib.makeFunction(name: "paint")
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
    guard let state = try? gpu.device.makeRenderPipelineState(descriptor: descriptor),
      let vb = gpu.device.makeBuffer(
        bytes: rig.vertices, length: MemoryLayout<Puppet.Vertex>.stride * rig.vertices.count),
      let ib = gpu.device.makeBuffer(bytes: rig.indices, length: 4 * rig.indices.count)
    else { return nil }
    pipeline = state
    self.rig = rig
    self.size = size
    vertices = vb
    indices = ib
  }

  func encode(_ cmd: MTLCommandBuffer, source: MTLTexture, target: MTLTexture, time: Float) -> Bool
  {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    let matrices = rig.palette(time)
    guard let buffer = source.device.makeBuffer(bytes: matrices, length: 64 * matrices.count),
      let encoder = cmd.makeRenderCommandEncoder(descriptor: pass)
    else { return false }
    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBuffer(vertices, offset: 0, index: 0)
    encoder.setVertexBuffer(buffer, offset: 0, index: 1)
    var size = size
    encoder.setVertexBytes(&size, length: 8, index: 2)
    encoder.setFragmentTexture(source, index: 0)
    encoder.drawIndexedPrimitives(
      type: .triangle, indexCount: rig.indices.count, indexType: .uint32, indexBuffer: indices,
      indexBufferOffset: 0)
    encoder.endEncoding()
    return true
  }
}
