import AppKit
import Metal

func testRibbon() throws {
  let settings: JSON = [
    "initializer": [
      ["name": "sizerandom", "min": 16, "max": 16],
      ["name": "colorrandom", "min": "255 128 0", "max": "255 128 0"],
    ],
    "operator": [["name": "alphafade", "fadeintime": 0.1, "fadeouttime": 0.25]],
  ]
  let style = RibbonStyle(
    settings: settings, overrides: ["size": 2, "colorn": "0.5 0.5 1"],
    scale: 0.5, gain: 2, count: 32, rate: 30)
  let recoloured = RibbonStyle(
    settings: settings, overrides: [:], scale: 2, gain: 3, count: 32, rate: 30,
    colour: .init(r: 0, g: 0.5, b: 1))
  precondition(recoloured.first == SIMD3(0, 0.5, 1) && recoloured.last == recoloured.first)
  precondition(recoloured.size == SIMD2(repeating: 32) && recoloured.gain == 3)
  precondition(style.opacity(age: 0) == 0 && style.opacity(age: 0.1) == 1)
  precondition(abs(style.opacity(age: 0.625) - 0.5) < 0.001)
  var ribbon = Ribbon(style, lifetime: 1)
  let start = CGPoint(x: 8, y: 32)
  let end = CGPoint(x: 120, y: 32)
  precondition(ribbon.update(start, time: 0).isEmpty)
  let strip = ribbon.update(end, time: 0.2)
  precondition(strip.count == 10 && strip.first!.color.w == 1 && strip.last!.color.w == 0)
  let held = ribbon.update(end, time: 0.35)
  precondition(held.map(\.positionUV) == strip.map(\.positionUV))
  precondition(held.first!.color.w < 1 && held.last!.color.w == 1)
  precondition(ribbon.update(nil, time: 0.4).isEmpty && ribbon.update(start, time: 0.5).isEmpty)
  let fast = RibbonStyle(settings: settings, overrides: [:], scale: 1, gain: 1, count: 4, rate: 100)
  var sweep = Ribbon(fast, lifetime: 1)
  _ = sweep.update(start, time: 0)
  let sampled = sweep.update(end, time: 0.055)
  precondition(sampled.count == 2 * (3 * fast.subdivisions + 1))
  precondition(sampled.first!.positionUV.x > Float(start.x))
  precondition(sweep.update(end, time: 2).isEmpty)
  let renderer = RibbonGPU.shared!
  let descriptor = MTLTextureDescriptor.texture2DDescriptor(
    pixelFormat: .bgra8Unorm, width: 128, height: 64, mipmapped: false)
  descriptor.storageMode = .shared
  descriptor.usage = .renderTarget
  let target = renderer.gpu.device.makeTexture(descriptor: descriptor)!
  let buffer = renderer.gpu.device.makeBuffer(
    length: held.count * MemoryLayout<RibbonVertex>.stride, options: .storageModeShared)!
  let command = renderer.encode(
    held, size: SIMD2(128, 64), material: SIMD4(style.gain, 1, 0, 0), sprite: nil, output: target,
    vertexBuffer: buffer)!
  command.commit()
  command.waitUntilCompleted()
  if let error = command.error { throw error }
  var pixels = [UInt8](repeating: 0, count: 128 * 64 * 4)
  target.getBytes(&pixels, bytesPerRow: 512, from: MTLRegionMake2D(0, 0, 128, 64), mipmapLevel: 0)
  let center = (32 * 128 + 104) * 4
  precondition(pixels[3] == 0)
  precondition(
    pixels[center] == 0 && (110...135).contains(pixels[center + 1]) && pixels[center + 2] > 230)
  let width = (0..<64).filter { pixels[($0 * 128 + 104) * 4 + 2] > 120 }.count
  precondition((4...6).contains(width))
  let dim = renderer.encode(
    held, size: SIMD2(128, 64), material: .zero, sprite: nil, output: target, vertexBuffer: buffer)!
  dim.commit()
  dim.waitUntilCompleted()
  if let error = dim.error { throw error }
  target.getBytes(&pixels, bytesPerRow: 512, from: MTLRegionMake2D(0, 0, 128, 64), mipmapLevel: 0)
  precondition(pixels[center + 2] == 0)
  print("Metal trail width, tint, gain, interpolation, opacity and reset passed")
}
