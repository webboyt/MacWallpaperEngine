import AppKit
import ScreenCaptureKit

// Only a short-lived level passes from the audio callback to the renderer.
final class SceneAudio: NSObject, SCStreamOutput, SCStreamDelegate {
  private let lock = NSLock()
  private var sample: Float = 0
  private var timestamp = 0.0
  private let queue = DispatchQueue(label: "local.macwallpaperengine.level")
  @MainActor private var stream: SCStream?
  @MainActor private var closed = false
  @MainActor var failed: ((Error) -> Void)?

  var level: Float {
    lock.withLock { CACurrentMediaTime() - timestamp < 0.3 ? sample : 0 }
  }

  static func amplitude(_ samples: UnsafeBufferPointer<Float>) -> Float {
    guard !samples.isEmpty else { return 0 }
    var power: Float = 0
    for x in samples where x.isFinite { power += x * x }
    return min(1, sqrt(power / Float(samples.count)) * 5)
  }

  @MainActor
  func start() async throws {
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
    let rms = withExtendedLifetime(block) {
      Self.amplitude(
        UnsafeBufferPointer(
          start: UnsafeRawPointer(ptr).assumingMemoryBound(to: Float.self), count: length / 4))
    }
    lock.withLock {
      sample = max(sample * 0.85, rms)
      timestamp = CACurrentMediaTime()
    }
  }
}
