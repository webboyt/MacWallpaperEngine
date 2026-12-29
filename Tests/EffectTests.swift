import AppKit
import Metal

@MainActor
func testEffects(_ assets: Assets) throws {
  _ = try EffectGPU()
  var pixels = Data()
  for i in 0..<4096 {
    pixels.append(UInt8(i % 64 * 4))
    pixels.append(UInt8(i / 64 * 4))
    pixels.append(UInt8(i % 2 * 255))
    pixels.append(255)
  }
  let source = try Texture.image(pixels, format: 0, width: 64, height: 64)
  func render(
    _ stack: EffectStack, _ t: Float, _ age: Float = 2, level: Float = 0,
    cursor: SIMD2<Float> = SIMD2(repeating: 0.5), history: [SIMD4<Float>] = [],
    touchX: Float = 0.5, field: RippleField? = nil, bands: SIMD16<Float>? = nil,
    idleSample: Float? = nil
  ) throws -> Data {
    let desc = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm,
      width: 64, height: 64, mipmapped: false)
    desc.storageMode = .shared
    desc.usage = [.shaderWrite, .renderTarget]
    let target = stack.gpu.device.makeTexture(descriptor: desc)!
    let command = stack.encode(
      to: target, time: t, touch: SIMD4(touchX, 0.5, age, 0), level: level, cursor: cursor,
      history: history, field: field, bands: bands, idleSample: idleSample)!
    command.commit()
    command.waitUntilCompleted()
    if let error = command.error { throw error }
    var bytes = Data(count: 64 * 64 * 4)
    bytes.withUnsafeMutableBytes {
      target.getBytes(
        $0.baseAddress!, bytesPerRow: 256, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
    }
    return bytes
  }
  try testParticles(assets)
  let raw = puppetFixture()
  let layerSettings: JSON = ["animation": 7, "rate": 1]
  let puppet = try Puppet(raw, layer: layerSettings)
  precondition(abs(puppet.palette(0.5)[1].columns.3.x - 8) < 0.001)
  precondition(abs(puppet.palette(1.5)[1].columns.3.x - 8) < 0.001)
  for n in [0, 10, 36, 90, 216, raw.count - 8] {
    precondition((try? Puppet(Data(raw.prefix(n)), layer: layerSettings)) == nil)
  }
  try raw.write(to: assets.root.appendingPathComponent("rig.mdl"))
  let rig = EffectStack(
    ["animationlayers": [layerSettings]], image: source, assets: assets, puppet: "rig.mdl")!
  let poseA = try render(rig, 0)
  let poseB = try render(rig, 1)
  precondition(poseA != poseB && poseA.contains(255))
  let amplitude = [Float(0.1), -0.1].withUnsafeBufferPointer { SceneAudio.amplitude($0) }
  precondition(abs(amplitude - 0.5) < 0.001)
  let pulse: JSON = [
    "file": "effects/pulse/effect.json", "passes": [["combos": ["AUDIOPROCESSING": 1]]],
  ]
  let reactive = EffectStack(["effects": [pulse]], image: source, assets: assets)!
  let silent = try render(reactive, 0)
  let threshold = try render(reactive, 0, level: amplitude)
  let loud = try render(reactive, 0, level: 0.75)
  precondition(reactive.reactive && silent == threshold && silent != loud)
  let analyzer = SceneAudio()
  let signal = (0..<512).map { sin(Float($0) * Float.pi / 8) }
  let spectrum = signal.withUnsafeBufferPointer { analyzer.analyze($0).bands }
  precondition(spectrum[9] > 0.9 && spectrum[1] < 0.01)
  let tuned: JSON = [
    "file": "effects/pulse/effect.json",
    "passes": [
      [
        "combos": ["AUDIOPROCESSING": 3],
        "constantshadervalues": ["frequencymin": 9, "frequencymax": 9, "audioexponent": 2.0],
      ]
    ],
  ]
  let selective = EffectStack(["effects": [tuned]], image: source, assets: assets)!
  let inBand = try render(selective, 0, bands: spectrum)
  let outOfBand = try render(reactive, 0, bands: spectrum)
  precondition(inBand != silent && outOfBand == silent)
  let audioReport = Compatibility.analyze(
    ["objects": [["image": "models/test.json", "effects": [tuned]]]], assets)
  precondition(
    audioReport.status == .partial
      && audioReport.supported.contains("Pulse frequency bands (opt-in)"))
  for name in ["bloom", "godrays"] {
    let effect: JSON = ["file": "effects/\(name)/effect.json"]
    let stack = EffectStack(["effects": [effect]], image: source, assets: assets)!
    let lit = try render(stack, 0)
    precondition(lit != silent)
  }
  print(
    "Skeletal skinning, malformed models, synthetic audio pulses, bloom and light shafts passed")
  for name in [
    "waterripple", "waterwaves", "waterflow", "swing", "breathing", "fire",
    "shake", "spin", "scroll", "transform", "distortion", "foliagesway",
  ] {
    let effect: JSON = [
      "file": "effects/\(name)/effect.json",
      "passes": [
        ["constantshadervalues": ["ui_editor_properties_animation_speed": ["value": 0.4]]]
      ],
    ]
    let object: JSON = ["effects": [effect], "image": "models/test.json"]
    let report = Compatibility.analyze(["objects": [object]], assets)
    precondition(
      report.status == .partial && report.supported.contains("Metal approximation: \(name)"))
    let stack = EffectStack(object, image: source, assets: assets)!
    let first = try render(stack, 0)
    let second = try render(stack, 0.37)
    precondition(first != second, name)
    if stack.interactive {
      let touched = try render(stack, 0.37, 0.35)
      precondition(touched != second, name)
      let fading = try render(stack, 0.37, 0.8)
      precondition(fading != second, name)
      let settled = try render(stack, 0.37, 1)
      precondition(settled == second, name)
      let peak = zip(touched, second).map { abs(Int($0) - Int($1)) }.max()!
      precondition((40...95).contains(peak), "Unexpected water response for \(name): \(peak)")
    }
  }
  let mask = assets.root.appendingPathComponent("materials/masks/test.tex")
  try FileManager.default.createDirectory(
    at: mask.deletingLastPathComponent(), withIntermediateDirectories: true)
  let header = Data("TEXV0005\0TEXI0001\0".utf8) + words([9, 0, 2, 1, 2, 1, 0])
  let body = Data("TEXB0001\0".utf8) + words([1, 1, 2, 1, 2]) + Data([0, 255])
  try (header + body).write(to: mask)
  let mapped: JSON = [
    "file": "effects/waterripple/effect.json",
    "passes": [["textures": [NSNull(), "masks/test", "masks/test"]]],
  ]
  let mappedStack = EffectStack(["effects": [mapped]], image: source, assets: assets)!
  let textures = EffectTextures()
  let gpu = mappedStack.gpu
  let red = textures.map(
    "materials/masks/test.tex", assets: assets, gpu: gpu, redOnly: true, limit: 1024, budget: 1024)!
  let cached = textures.map(
    "materials/masks/test.tex", assets: assets, gpu: gpu, redOnly: true, limit: 1024, budget: 1024)!
  let colour = textures.map(
    "materials/masks/test.tex", assets: assets, gpu: gpu, redOnly: false, limit: 1024, budget: 1024)!
  precondition(red.texture === cached.texture && red.texture.pixelFormat == .r8Unorm)
  precondition(colour.texture !== red.texture && colour.texture.pixelFormat == .rgba8Unorm)
  precondition(
    textures.map(
      "materials/masks/test.tex", assets: assets, gpu: gpu, redOnly: true, limit: 1024, budget: 0)
      == nil)
  let normalA = try render(mappedStack, 0)
  let normalB = try render(mappedStack, 0.38)
  precondition(normalA != normalB && normalA.prefix(32) == normalB.prefix(32))
  let key = mappedStack.controls[0].id
  var custom = Appearance.Motion()
  custom.effects[key] = .init(enabled: false)
  let hidden = try render(mappedStack.adjusted(custom), 0.38)
  precondition(hidden == silent && hidden != normalB)
  custom.effects[key] = .init(speed: 0)
  let frozen = try render(mappedStack.adjusted(custom), 0.38)
  precondition(frozen == normalA)
  custom.effects[key] = .init(strength: 2)
  let stronger = try render(mappedStack.adjusted(custom), 0.38)
  let restored = try render(mappedStack, 0.38)
  precondition(stronger != normalB && restored == normalB)
  let repeated = EffectStack(["effects": [mapped, mapped]], image: source, assets: assets)!
  precondition(repeated.controls[0].id != repeated.controls[1].id)
  custom.effects[key] = .init(enabled: false)
  let onlySecond = try render(repeated.adjusted(custom), 0.38)
  precondition(onlySecond == normalB)
  custom.effects[key] = .init(direction: 90)
  let rotated = try render(mappedStack.adjusted(custom), 0.38)
  precondition(rotated != normalB)
  // A clamped coverage texture and a tiling normal can appear in either order.
  // Use arbitrary names outside the usual mask and effect directories.
  let coverage = assets.root.appendingPathComponent("materials/edge.tex")
  let clamped = Data("TEXV0005\0TEXI0001\0".utf8) + words([9, 2, 2, 1, 2, 1, 0])
  try (clamped + body).write(to: coverage)
  try (header + body).write(to: assets.root.appendingPathComponent("materials/tile.tex"))
  let fade: JSON = [
    "file": "effects/pulse/effect.json",
    "passes": [
      [
        "combos": ["PULSECOLOR": 0, "PULSEALPHA": 1],
        "textures": [NSNull(), "tile", "edge"],
        "constantshadervalues": ["amount": 0.5, "power": 2, "speed": 0],
      ]
    ],
  ]
  let fadeStack = EffectStack(["effects": [fade]], image: source, assets: assets)!
  let faded = try render(fadeStack, 0)
  precondition(!fadeStack.animated && faded[3] == 255 && faded[255] == 16)
  let sway: JSON = [
    "file": "effects/foliagesway/effect.json",
    "passes": [["textures": [NSNull(), "edge", "tile"]]],
  ]
  let swaying = EffectStack(["effects": [sway]], image: source, assets: assets)!
  let swayA = try render(swaying, 0)
  let swayB = try render(swaying, 0.3)
  precondition(swayA != swayB && swayA.prefix(32) == swayB.prefix(32))
  for slots in [["tile", "edge"], ["edge", "tile"]] {
    let pass: JSON = ["textures": [NSNull(), slots[0], slots[1]]]
    let effect: JSON = ["file": "effects/waterripple/effect.json", "passes": [pass]]
    let binding = SceneEffect(effect, assets: assets)!
    precondition(binding.mask == "materials/edge.tex" && binding.detail == "materials/tile.tex")
    let stack = EffectStack(["effects": [effect]], image: source, assets: assets)!
    let ambient = try render(stack, 0.38)
    let dry = try render(stack, 0.38, 0.1, touchX: 0.1)
    let wet = try render(stack, 0.38, 0.1, touchX: 0.9)
    precondition(ambient == normalB && dry == ambient && wet != ambient)
  }
  let water: JSON = [
    "file": "effects/waterripple/effect.json",
    "passes": [["textures": ["masks/test"], "constantshadervalues": ["strength": 0]]],
  ]
  let single = EffectStack(["effects": [water]], image: source, assets: assets)!
  let double = EffectStack(["effects": [water, water]], image: source, assets: assets)!
  let oneRipple = try render(single, 0, 0.1)
  let twoRipples = try render(double, 0, 0.1)
  precondition(oneRipple == twoRipples)
  var pointer: JSON = [
    "file": "effects/cursorripple/effect.json", "passes": [["textures": ["masks/test"]]],
  ]
  let enabled = EffectStack(["effects": [water, pointer]], image: source, assets: assets)!
  pointer["visible"] = false
  let disabled = EffectStack(["effects": [water, pointer]], image: source, assets: assets)!
  let on = try render(enabled, 0, 0.1)
  let wake = try render(enabled, 0, 0.1, history: [SIMD4(0.8, 0.5, 0.25, 0)])
  precondition(wake != on)
  let off = try render(disabled, 0, 0.1)
  precondition(on != off && enabled.interactive && !disabled.interactive)
  // Use the coordinate ramps to measure displacement independently of the
  // alternating blue stripes. The simulation mask blocks the white half.
  func cursorStack(_ texture: String, strength: Float = 1) -> EffectStack {
    let pass: JSON = ["textures": [NSNull(), texture]]
    let settings: JSON = ["constantshadervalues": ["ripplestrength": strength]]
    let effect: JSON = ["file": "effects/cursorripple/effect.json", "passes": [pass, settings]]
    return EffectStack(["effects": [effect]], image: source, assets: assets)!
  }
  let force = cursorStack("masks/test")
  let rest = try render(force, 0)
  _ = try RippleKernels(force.gpu.device)
  let field = force.makeField()!
  let still = try render(force, 0, cursor: SIMD2(0.05, 0.5), field: field)
  precondition(field.activeTexture == nil)
  let disturbed = try render(force, 0.03, cursor: SIMD2(0.4, 0.5), field: field)
  precondition(field.activeTexture != nil)
  let traveling = try render(force, 0.06, cursor: SIMD2(0.4, 0.5), field: field)
  let separate = try render(force, 0.06, cursor: SIMD2(0.4, 0.5), field: force.makeField()!)
  let reset = try render(force, 1, cursor: SIMD2(0.4, 0.5), field: field)
  precondition(field.activeTexture == nil)
  precondition(still == rest && disturbed != rest && traveling != disturbed)
  precondition(separate == rest && reset == rest)
  let settledField = force.makeField()!
  _ = try render(force, 0, cursor: SIMD2(0.05, 0.5), field: settledField)
  _ = try render(force, 0.03, cursor: SIMD2(0.4, 0.5), field: settledField)
  for step in 1...256 {
    let command = gpu.queue.makeCommandBuffer()!
    precondition(
      settledField.advance(command, time: 0.03 + Float(step) / 30, cursor: SIMD2(0.4, 0.5)))
    command.commit()
    command.waitUntilCompleted()
    if let error = command.error { throw error }
  }
  precondition(settledField.activeTexture == nil)
  let afterIdle = try render(
    force, 60.03, cursor: SIMD2(0.05, 0.5), field: settledField, idleSample: 60)
  precondition(afterIdle != rest && settledField.activeTexture != nil)
  let slow = force.makeField()!
  let balanced = force.makeField()!
  for grid in [slow, balanced] {
    _ = try render(force, 0, cursor: SIMD2(0.0625, 0.5), field: grid)
  }
  _ = try render(force, 1 / 30, cursor: SIMD2(0.1875, 0.5), field: balanced)
  let normalWave = try render(force, 2 / 30, cursor: SIMD2(0.3125, 0.5), field: balanced)
  let slowWave = try render(force, 1 / 15, cursor: SIMD2(0.3125, 0.5), field: slow)
  precondition(slowWave == normalWave && slowWave != rest)
  for y in 0..<64 {
    let dry = (y * 256 + 160)..<((y + 1) * 256)
    precondition(disturbed[dry] == rest[dry] && traveling[dry] == rest[dry])
  }
  let active = try render(force, 0, 0.15, touchX: 0.2)
  let blocked = try render(force, 0, 0.15, touchX: 0.8)
  let muted = try render(cursorStack("masks/test", strength: 0), 0, 0.15, touchX: 0.2)
  precondition(blocked == rest && muted == rest)
  let displacement = stride(from: 2, to: rest.count, by: 4).map {
    abs(Int(active[$0]) - Int(rest[$0]))
  }.max()!
  precondition((8...14).contains(displacement), "Cursor ripple displacement: \(displacement)")
  let renamed = mask.deletingLastPathComponent().appendingPathComponent("alternate.tex")
  try FileManager.default.copyItem(at: mask, to: renamed)
  let same = try render(cursorStack("masks/alternate"), 0, 0.15, touchX: 0.2)
  precondition(active == same)
  let other = cursorStack("masks/alternate")
  let otherField = other.makeField()!
  _ = try render(other, 0, cursor: SIMD2(0.05, 0.5), field: otherField)
  let sameWave = try render(other, 0.03, cursor: SIMD2(0.4, 0.5), field: otherField)
  precondition(sameWave == disturbed)
  let sweep = try render(force, 0, 0.1, history: [SIMD4(0.2, 0.5, 0.2, 0)], touchX: 0.8)
  let pause = try render(force, 0, 0.1, history: [SIMD4(0.2, 0.5, 0.4, 0)], touchX: 0.8)
  let middle = (37 * 64 + 31) * 4 + 1
  precondition(sweep[middle] != rest[middle] && pause[middle] == rest[middle])
  for y in 0..<64 {
    let blockedRow = (y * 256 + 192)..<((y + 1) * 256)
    precondition(sweep[blockedRow] == rest[blockedRow])
  }
  let iris: JSON = [
    "file": "effects/iris/effect.json",
    "passes": [["textures": ["masks/test"], "constantshadervalues": ["scale": 0.7]]],
  ]
  let eyes = EffectStack(["effects": [iris]], image: source, assets: assets)!
  let wide = try Texture.image(
    Data(repeating: 255, count: 10000 * 4 * 4), format: 0, width: 10000, height: 4)
  let scaled = EffectStack(["effects": [iris]], image: wide, assets: assets)
  precondition(scaled?.animated == true && scaled?.interactive == false)
  let left = try render(eyes, 0, cursor: SIMD2(0, 0.5))
  let right = try render(eyes, 0, cursor: SIMD2(1, 0.5))
  let glance = try render(eyes, 1.2)
  precondition(left == right && left.prefix(32) == glance.prefix(32) && left != glance)
  let masked: JSON = [
    "file": "effects/swing/effect.json", "passes": [["textures": ["masks/test"]]],
  ]
  let layer: JSON = ["image": "models/test.json", "effects": [masked, masked]]
  let stack = EffectStack(layer, image: source, assets: assets)!
  precondition(EffectStack(layer, image: source, assets: assets, budget: 32) == nil)
  let parent = CALayer()
  parent.frame = CGRect(x: 0, y: 0, width: 64, height: 64)
  parent.contents = source
  let surface = EffectSurface(stack, parent: parent, image: source)
  surface.draw(mouse: nil, root: parent)
  let deadline = Date().addingTimeInterval(3)
  while parent.contents != nil && Date() < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
  }
  precondition(parent.contents == nil)
  surface.stop()
  precondition(parent.contents != nil && parent.sublayers?.first == nil)
  let first = try render(stack, 0)
  let next = try render(stack, 0.6)
  let row = 42 * 256
  precondition(first[row..<row + 40] == next[row..<row + 40])
  precondition(first[row + 200..<row + 240] != next[row + 200..<row + 240])
  try FileManager.default.removeItem(at: mask)
  precondition(EffectStack(layer, image: source, assets: assets) == nil)
  precondition(
    Compatibility.analyze(["objects": [layer]], assets).missing.contains("Missing mask: swing"))
  precondition(
    SceneEffect(["file": "effects/fire/effect.json", "visible": ["value": false]]) == nil)
  precondition(SceneEffect(["file": "effects/workshop/123/fire/effect.json"]) == nil)
  let rg = try Texture.image(Data([101, 210]), format: 8, width: 1, height: 1)
  let data = rg.dataProvider!.data!
  precondition(CFDataGetBytePtr(data)[1] == 210)
  print("Metal animation and interactive ripple pixels passed")

  // Optional read-only integration check for a local scene. No desktop or web content.
  for path in CommandLine.arguments.dropFirst() {
    let folder = URL(fileURLWithPath: path)
    let local = try Assets(folder)
    let description = try json(local.read("scene.json"))
    let manifest = (try? json(local.read("project.json"))) ?? [:]
    let settings = WallpaperSettings(manifest, scene: description)
    let scene = try Scene(settings.resolve(description), local, properties: settings.values)
    print(
      "\(folder.lastPathComponent): \(settings.fields.count) controls, \(scene.items.reduce(0) { $0 + $1.scripts.count }) scripted properties"
    )
    let groups = scene.particles.values.flatMap { $0 }
    if !scene.clocks.isEmpty {
      let screen = NSScreen.main!
      let visible = screen.visibleFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
      for fit in [false, true] {
        let desktop = Desktop(screen, .scene(scene), show: false, fitScene: fit)
        defer { desktop.close() }
        let root = desktop.window.contentView!.layer!
        for clock in desktop.overlays.clocks {
          let box = clock.layer.convert(clock.layer.bounds, to: root)
          precondition(
            visible.contains(box) && clock.layer.superlayer!.bounds.contains(clock.layer.frame))
          print("Clock fit=\(fit): \(box) inside \(visible)")
        }
      }
    }
    if !scene.clocks.isEmpty || groups.contains(where: \.rope) {
      let desktop = Desktop(NSScreen.main!, .scene(scene), show: false, fitScene: true)
      defer { desktop.close() }
      let overlays = desktop.overlays
      precondition(overlays.clocks.count == scene.clocks.values.flatMap { $0 }.count)
      print(
        "\(folder.lastPathComponent): \(overlays.clocks.count) clocks, \(overlays.ribbons.count) Metal trails, \(overlays.ropes.count) fallback trails"
      )
      for rope in overlays.ropes {
        rope.update(CGPoint(x: 50, y: 50), time: 0)
        rope.update(CGPoint(x: 300, y: 100), time: 0.1)
      }
      for ribbon in overlays.ribbons {
        ribbon.update(CGPoint(x: 50, y: 50), time: 0)
        ribbon.update(CGPoint(x: 300, y: 100), time: 0.1)
      }
    }
    let showers = groups.filter(\.downpour)
    if !showers.isEmpty {
      let rain = CALayer()
      rain.frame = CGRect(origin: .zero, size: scene.size)
      var trails = [CAEmitterLayer]()
      var remaining = 2048
      for group in showers {
        group.render(in: rain, size: scene.size, scale: 1, trails: &trails, remaining: &remaining)
      }
      if rain.sublayers != nil { checkDownpour(rain, fullScreen: false) }
    }
    let report = Compatibility.analyze(description, local, manifest: manifest)
    if report.missing.contains("Particle refraction (skipped)") {
      precondition(
        !groups.contains { $0.requiresRefraction && !$0.downpour } && scene.skipped > 0)
      print("Refractive particle masks excluded from \(folder.lastPathComponent)")
    }
    let trails = groups.filter { $0.emitters.contains(where: $0.tracks) }
    for group in groups where group.additive {
      guard let sprite = group.sprite, let data = sprite.dataProvider?.data else { continue }
      let pixels = CFDataGetBytePtr(data)!
      var transparent = 0
      for i in stride(from: 0, to: sprite.bytesPerRow * sprite.height, by: 4) {
        precondition(pixels[i + 3] == max(pixels[i], pixels[i + 1], pixels[i + 2]))
        if pixels[i + 3] == 0 { transparent += 1 }
      }
      print("Additive sprite \(sprite.width)x\(sprite.height): \(transparent) transparent pixels")
    }
    print(
      "\(folder.lastPathComponent): \(groups.count) particle groups, \(trails.count) pointer-linked"
    )
    var animated = 0
    let stacks = scene.items.compactMap(\.effects)
    var edits = Appearance()
    for control in stacks.flatMap(\.controls) {
      precondition(edits.motion.effects[control.id] == nil)
      edits.motion.effects[control.id] = .init(strength: 0.6, speed: 1.3)
    }
    let preset = try Appearance.decode(edits.encoded())
    precondition(preset == edits)
    for stack in stacks {
      if try render(stack, 0) != render(stack, 0.41) { animated += 1 }
      if !stack.controls.isEmpty { _ = try render(stack.adjusted(preset.motion), 0.41) }
    }
    print(
      "\(folder.lastPathComponent): \(stacks.count) Metal layers, \(animated) changed between frames, \(edits.motion.effects.count) adjusted effects"
    )
    if stacks.contains(where: \.animated) {
      precondition(animated > 0)
    } else {
      precondition(
        !groups.isEmpty || !scene.clocks.isEmpty,
        "Expected an animated layer, clock or particle group")
    }
  }
}
