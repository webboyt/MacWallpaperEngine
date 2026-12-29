import IOKit.ps
import SwiftUI

extension NSScreen {
  var displayID: CGDirectDisplayID {
    (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
  }
}

struct PlaybackSettings: Codable, Equatable {
  enum Rate: Int, Codable, CaseIterable {
    case fifteen = 15
    case twentyFour = 24
    case thirty = 30
    case sixty = 60
    case display = 0
  }

  enum Profile: String, CaseIterable {
    case saver = "Battery Saver"
    case balanced = "Balanced"
    case quality = "High Quality"
    case custom = "Custom"

    var settings: PlaybackSettings? {
      switch self {
      case .saver: return PlaybackSettings(pluggedIn: .twentyFour, battery: .fifteen)
      case .balanced: return PlaybackSettings()
      case .quality: return PlaybackSettings(pluggedIn: .display, battery: .sixty)
      case .custom: return nil
      }
    }
  }

  var pluggedIn = Rate.thirty
  var battery = Rate.thirty
  var reduceInLowPower = true
  var pauseOnBattery = false
  var pauseFullscreen = true

  var profile: Profile { Profile.allCases.first { $0.settings == self } ?? .custom }

  func fps(on power: PowerState, maximum: Int) -> Int {
    let rate = power.onBattery ? battery : pluggedIn
    let limit = maximum > 0 ? maximum : 60
    let fps = rate == .display ? limit : min(limit, rate.rawValue)
    return reduceInLowPower && power.lowPower ? min(15, fps) : fps
  }

  static func load(_ defaults: UserDefaults) -> Self {
    guard let data = defaults.data(forKey: "playbackSettings"),
      let settings = try? JSONDecoder().decode(Self.self, from: data)
    else { return Self() }
    return settings
  }

  func save(_ defaults: UserDefaults) {
    defaults.set(try? JSONEncoder().encode(self), forKey: "playbackSettings")
  }
}

struct PowerState: Equatable {
  var onBattery = false
  var lowPower = false

  static var current: Self {
    let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
    let source = info.flatMap {
      IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() as String?
    }
    return Self(
      onBattery: source == kIOPSBatteryPowerValue,
      lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
  }
}

// Delivered on the main run loop when the Mac changes power source.
final class PowerMonitor {
  static let changed = Notification.Name("WallpaperPowerChanged")
  private let source: CFRunLoopSource?

  init() {
    source = IOPSCreateLimitedPowerNotification(
      { _ in
        NotificationCenter.default.post(name: PowerMonitor.changed, object: nil)
      }, nil)?.takeRetainedValue()
    if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
  }

  deinit { if let source { CFRunLoopSourceInvalidate(source) } }
}

struct PlaybackPolicy {
  var settings: PlaybackSettings
  var power = PowerState()
  var manual = false
  var sleeping = false
  var displaysAsleep = false
  var locked = false
  var inactive = false
  var covered = Set<CGDirectDisplayID>()

  var globalPause: String? {
    if manual { return "Manual" }
    if sleeping || displaysAsleep { return "Sleep" }
    if locked || inactive { return "Screen locked" }
    if settings.pauseOnBattery && power.onBattery { return "On battery" }
    return nil
  }

  func paused(_ display: CGDirectDisplayID) -> Bool {
    globalPause != nil || (settings.pauseFullscreen && covered.contains(display))
  }

  // Window Server and CGDisplayBounds both use top-left global coordinates.
  // Read only geometry, opacity, level and owner PID. No image capture or AX.
  static func fullscreenBounds() -> [CGRect] {
    guard
      let windows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [NSDictionary]
    else { return [] }
    return coveringWindows(windows)
  }

  static func coveringWindows(_ windows: [NSDictionary]) -> [CGRect] {
    windows.compactMap { window in
      guard window[kCGWindowLayer] as? Int == 0,
        let owner = window[kCGWindowOwnerPID] as? Int32, owner != getpid(),
        let alpha = window[kCGWindowAlpha] as? Double, alpha >= 0.99,
        let bounds = window[kCGWindowBounds] as? NSDictionary
      else { return nil }
      return CGRect(dictionaryRepresentation: bounds)
    }
  }

  static func coveredDisplays(_ screens: [CGDirectDisplayID: CGRect], windows: [CGRect])
    -> Set<CGDirectDisplayID>
  {
    Set(
      screens.compactMap { id, screen in
        guard !screen.isEmpty else { return nil }
        return windows.contains { $0.contains(screen.insetBy(dx: 1, dy: 1)) } ? id : nil
      })
  }
}

struct PerformanceEditor: View {
  @State private var settings: PlaybackSettings
  @State private var profile: PlaybackSettings.Profile
  private let apply: (PlaybackSettings) -> Void
  private let done: () -> Void

  init(
    _ settings: PlaybackSettings, apply: @escaping (PlaybackSettings) -> Void,
    done: @escaping () -> Void
  ) {
    _settings = State(initialValue: settings)
    _profile = State(initialValue: settings.profile)
    self.apply = apply
    self.done = done
  }

  private func rate(_ label: String, _ binding: Binding<PlaybackSettings.Rate>) -> some View {
    Picker(label, selection: binding) {
      ForEach(PlaybackSettings.Rate.allCases, id: \.self) { rate in
        Text(rate == .display ? "Display refresh rate" : "\(rate.rawValue) FPS").tag(rate)
      }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          Picker("Profile", selection: $profile) {
            ForEach(PlaybackSettings.Profile.allCases, id: \.self) { Text($0.rawValue).tag($0) }
          }
          .onChange(of: profile) { if let preset = $0.settings { settings = preset } }
        }
        Section {
          rate("Plugged in", $settings.pluggedIn)
          rate("On battery", $settings.battery).disabled(settings.pauseOnBattery)
          Toggle("Limit to 15 FPS in Low Power Mode", isOn: $settings.reduceInLowPower)
        } header: {
          Text("Frame rate")
        } footer: {
          Text(
            "Limits scene effects, scripts and pointer updates. Movies, web pages and Core Animation use their own timing."
          )
        }
        Section {
          Toggle("Pause on battery", isOn: $settings.pauseOnBattery)
          Toggle("Pause displays covered by a full-screen window", isOn: $settings.pauseFullscreen)
        } header: {
          Text("Automatic pause")
        } footer: {
          Text(
            "Playback also pauses during sleep and screen lock. Web wallpapers reload when resumed."
          )
        }
      }.formStyle(.grouped)
      Divider()
      HStack {
        Button("Restore Defaults") {
          settings = .init()
          profile = .balanced
        }
        Spacer()
        Text("Saved automatically").font(.caption).foregroundStyle(.secondary)
        Button("Done", action: done).keyboardShortcut(.defaultAction)
      }.padding(16)
    }
    .frame(width: 462, height: 470)
    .onChange(of: settings) { next in
      if profile.settings != next { profile = .custom }
      apply(next)
    }
  }
}
