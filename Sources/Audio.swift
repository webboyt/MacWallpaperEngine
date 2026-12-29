import Accelerate
import AppKit
import ScreenCaptureKit

// Only short-lived levels pass from the audio callback to the renderer.
final class SceneAudio: NSObject, SCStreamOutput, SCStreamDelegate {
  private let lock = NSLock()
  struct Levels: Sendable, Equatable {
    var overall: Float = 0
    var bands = SIMD16<Float>.zero
  }
  private var sample = Levels()
  private var timestamp = 0.0
  private let queue = DispatchQueue(label: "local.macwallpaperengine.level")
  @MainActor private var stream: SCStream?
  @MainActor private var closed = false
  @MainActor var failed: ((Error) -> Void)?

  var levels: Levels {
    lock.withLock { CACurrentMediaTime() - timestamp < 0.3 ? sample : Levels() }
  }

  // ScreenCaptureKit supplies mono 48 kHz float PCM. Limit the window to the
  // current callback and discard the transform immediately after reduction.
  private let transform = try? vDSP.DiscreteFourierTransform(
    previous: nil, count: 512, direction: .forward, transformType: .complexComplex,
    ofType: Float.self)

  func analyze(_ samples: UnsafeBufferPointer<Float>) -> Levels {
    var result = Levels(overall: Self.amplitude(samples))
    guard let transform, samples.count >= 32 else { return result }
    let count = min(512, samples.count)
    var signal = [Float](repeating: 0, count: 512)
    for i in 0..<count where samples[i].isFinite {
      let window = 0.5 - 0.5 * cos(2 * Float.pi * Float(i) / Float(count - 1))
      signal[i] = samples[i] * window
    }
    let zeros = [Float](repeating: 0, count: 512)
    var real = zeros
    var imaginary = zeros
    transform.transform(
      inputReal: signal, inputImaginary: zeros, outputReal: &real, outputImaginary: &imaginary)
    let edges = [1, 2, 3, 4, 5, 7, 10, 14, 20, 28, 39, 54, 74, 101, 138, 188, 256]
    for i in 0..<16 {
      var peak: Float = 0
      for j in edges[i]..<edges[i + 1] {
        peak = max(peak, hypot(real[j], imaginary[j]))
      }
      result.bands[i] = min(1, log10(1 + peak * 160 / Float(count)))
    }
    return result
  }

  static func amplitude(_ samples: UnsafeBufferPointer<Float>) -> Float {
    guard !samples.isEmpty else { return 0 }
    var power: Float = 0
    for x in samples where x.isFinite { power += x * x }
    return min(1, sqrt(power / Float(samples.count)) * 5)
  }

  @MainActor
  func start() async throws {
    guard !closed else { return }
    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    guard !closed else { return }
    guard let display = content.displays.first else {
      throw Failure("No display for system audio capture.")
    }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let config = SCStreamConfiguration()
    config.capturesAudio = true
    config.excludesCurrentProcessAudio = true
    config.channelCount = 1
    config.sampleRate = 48000
    config.width = 2
    config.height = 2
    config.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 1)
    let source = SCStream(filter: filter, configuration: config, delegate: self)
    try source.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
    try await source.startCapture()
    if closed { try? await source.stopCapture() } else { stream = source }
  }

  @MainActor
  func stop() {
    closed = true
    failed = nil
    if let stream { Task { try? await stream.stopCapture() } }
    stream = nil
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    Task { @MainActor [weak self] in self?.failed?(error) }
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard type == .audio, buffer.isValid, let format = buffer.formatDescription,
      let audio = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
      audio.mFormatID == kAudioFormatLinearPCM, audio.mFormatFlags & kAudioFormatFlagIsFloat != 0,
      audio.mBitsPerChannel == 32, let block = buffer.dataBuffer
    else { return }
    var length = 0
    var ptr: UnsafeMutablePointer<Int8>?
    guard
      CMBlockBufferGetDataPointer(
        block, atOffset: 0, lengthAtOffsetOut: &length,
        totalLengthOut: nil, dataPointerOut: &ptr) == noErr, let ptr
    else { return }
    let next = withExtendedLifetime(block) {
      analyze(
        UnsafeBufferPointer(
          start: UnsafeRawPointer(ptr).assumingMemoryBound(to: Float.self), count: length / 4))
    }
    lock.withLock {
      let now = CACurrentMediaTime()
      let decay: Float = now - timestamp < 0.3 ? 0.85 : 0
      sample.overall = max(sample.overall * decay, next.overall)
      for i in 0..<16 { sample.bands[i] = max(sample.bands[i] * decay, next.bands[i]) }
      timestamp = now
    }
  }
}
