import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppearanceDraft: ObservableObject {
  let source: URL
  let title: String
  let initial: Appearance
  let hasCreatorSettings: Bool
  let isWeb: Bool
  let isScene: Bool
  let hasParticles: Bool
  let hasRopes: Bool
  let hasParallax: Bool
  let controls: [EffectStack.Control]
  private let change: (Appearance) -> Void
  @Published var edits: Appearance {
    didSet { if oldValue != edits && edits.valid { change(edits) } }
  }

  init(project: Project, defaults: UserDefaults, change: @escaping (Appearance) -> Void) {
    source = project.source
    title = project.title
    hasCreatorSettings = !project.settings.fields.isEmpty
    initial = Appearance.load(project.source, from: defaults)
    edits = initial
    self.change = change
    if case .web = project.content { isWeb = true } else { isWeb = false }
    if case .scene(let scene) = project.content {
      isScene = true
      let groups = scene.particles.values.flatMap { $0 }
      hasParticles = groups.contains { group in
        !group.rope || group.emitters.contains { !group.tracks($0) }
      }
      hasRopes = groups.contains { $0.rope && $0.emitters.contains(where: $0.tracks) }
      hasParallax = scene.items.contains {
        Scene.mouseDepth($0.object, general: scene.general) != .zero
      }
      controls = scene.items.flatMap { $0.effects?.controls ?? [] }
    } else {
      isScene = false
      hasParticles = false
      hasRopes = false
      hasParallax = false
      controls = []
    }
  }

  func effect(_ id: String) -> Binding<Appearance.Effect> {
    Binding(
      get: { self.edits.motion.effects[id] ?? .init() },
      set: { next in
        self.edits.motion.effects[id] = next == .init() ? nil : next
      })
  }
}

struct AppearanceEditor: View {
  @ObservedObject var draft: AppearanceDraft
  @ObservedObject var library: Library
  let defaults: UserDefaults
  let creatorSettings: () -> Void
  let done: () -> Void
  @State private var tab = 0
  @State private var copying = false
  @State private var presets = [String: Data]()
  @State private var error: String?
  private let presetsKey = "appearancePresets"

  var body: some View {
    VStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: draft.title).font(.title2.bold()).lineLimit(1).truncationMode(.middle)
            Label("Live on desktop · Saved automatically", systemImage: "checkmark.circle")
              .font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          presetMenu.fixedSize()
        }
        Picker("Adjustments", selection: $tab) {
          Text("Colour").tag(0)
          Text("Position").tag(1)
          if draft.isScene { Text("Effects").tag(2) }
        }.pickerStyle(.segmented).labelsHidden()
      }.padding(18)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          switch tab {
          case 0: colours
          case 1: position
          default: effects
          }
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
      }
      Divider()
      HStack {
        Button("Reset All") { draft.edits = .init() }.disabled(draft.edits == .init())
        Button("Revert") { draft.edits = draft.initial }.disabled(draft.edits == draft.initial)
          .help("Restore the adjustments from when this window opened")
        Spacer()
        if draft.hasCreatorSettings { Button("Creator Settings…", action: creatorSettings) }
        Button("Done", action: done).keyboardShortcut(.defaultAction).buttonStyle(
          .borderedProminent)
      }.padding(16)
    }
    .frame(minWidth: 460, minHeight: 430)
    .onAppear { presets = defaults.dictionary(forKey: presetsKey) as? [String: Data] ?? [:] }
    .sheet(isPresented: $copying) {
      let current = Wallpaper.key(draft.source)
      ColourTargets(items: library.items.filter { $0.id != current }) { urls in
        draft.edits.copyColours(to: urls, in: defaults)
      }
    }
    .alert(
      "Preset error", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
    ) {
      Button("OK") { error = nil }
    } message: {
      Text(error ?? "")
    }
  }

  private func reset<T: Equatable>(_ binding: Binding<T>, _ original: T, _ title: String)
    -> some View
  {
    Button {
      binding.wrappedValue = original
    } label: {
      Image(systemName: "arrow.counterclockwise").frame(width: 18)
    }.buttonStyle(.borderless).disabled(binding.wrappedValue == original)
      .help("Reset \(title)").accessibilityLabel("Reset \(title)")
  }

  private func slider(
    _ title: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>,
    _ original: Double = 1, unit: String = "×"
  ) -> some View {
    let bounded = Binding(
      get: { binding.wrappedValue },
      set: { number in
        guard number.isFinite else { return }
        binding.wrappedValue = min(range.upperBound, max(range.lowerBound, number))
      })
    return HStack(spacing: 8) {
      Text(title).frame(width: 106, alignment: .leading)
      Slider(value: bounded, in: range).accessibilityLabel(title)
      TextField(title, value: bounded, format: .number.precision(.fractionLength(0...2)))
        .labelsHidden().multilineTextAlignment(.trailing).monospacedDigit().frame(width: 64)
      Text(unit).foregroundStyle(.secondary).frame(width: 13)
      reset(binding, original, title)
    }
  }

  private func picker(_ title: String, _ rgb: Binding<Appearance.RGB>) -> some View {
    ColorPicker(
      title,
      selection: Binding(
        get: {
          let c = rgb.wrappedValue
          return Color(.sRGB, red: c.r, green: c.g, blue: c.b)
        },
        set: { value in
          guard let c = NSColor(value).usingColorSpace(.sRGB) else { return }
          rgb.wrappedValue = .init(
            r: min(1, max(0, c.redComponent)), g: min(1, max(0, c.greenComponent)),
            b: min(1, max(0, c.blueComponent)))
        }), supportsOpacity: false)
  }

  @ViewBuilder private var colours: some View {
    let c = $draft.edits.colours
    GroupBox {
      VStack(spacing: 11) {
        slider("Hue", c.hue, -180...180, 0, unit: "°")
        slider("Saturation", c.saturation, 0...2).disabled(draft.edits.colours.grayscale)
        slider("Brightness", c.brightness, -1...1, 0, unit: "")
        slider("Contrast", c.contrast, 0...2)
        slider("Gamma", c.gamma, 0.2...3)
        slider("Warmth", c.warmth, -1...1, 0, unit: "")
        Divider()
        HStack {
          Toggle("Grayscale", isOn: c.grayscale)
          Spacer()
          picker("Tint", c.tint)
          reset(c.tint, .white, "tint")
        }
      }.padding(9)
    }
    HStack {
      Button("Copy Colours To…") {
        if library.items.isEmpty && !library.loading { library.reload() }
        copying = true
      }
      Spacer()
      Button("Reset Colour") { draft.edits.colours = .init() }
    }
  }

  @ViewBuilder private var position: some View {
    let f = $draft.edits.framing
    GroupBox {
      VStack(alignment: .leading, spacing: 13) {
        if !draft.isWeb {
          Picker("Layout", selection: f.layout) {
            ForEach(Appearance.Layout.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode)
            }
          }.pickerStyle(.segmented).labelsHidden()
          Text(
            draft.isScene
              ? "Default follows Fit Entire Scene. Centre uses the scene’s original size."
              : "Default fills the display. Centre uses the video’s original size."
          ).font(.caption).foregroundStyle(.secondary)
        } else {
          Text("Web pages use the display as their viewport.").foregroundStyle(.secondary)
        }
        slider("Zoom", f.zoom, 0.25...4)
        slider("Horizontal", f.x, -50...50, 0, unit: "%")
        slider("Vertical", f.y, -50...50, 0, unit: "%")
        Divider()
        HStack {
          Toggle("Flip horizontally", isOn: f.flipX)
          Spacer()
          Toggle("Flip vertically", isOn: f.flipY)
        }
      }.padding(9)
    }
    Button("Reset Position") { draft.edits.framing = .init() }
  }

  @ViewBuilder private var effects: some View {
    let m = $draft.edits.motion
    Text("Values multiply the creator’s settings. Direction and threshold are offsets.")
      .font(.callout).foregroundStyle(.secondary)
    if draft.hasParallax { slider("Parallax", m.parallax, 0...4) }
    if draft.controls.contains(where: \.reactive) {
      slider("Sensitivity", m.sensitivity, 0...4)
      Text("Requires React to System Audio in the app menu.").font(.caption).foregroundStyle(
        .secondary)
    }
    if draft.hasRopes {
      GroupBox {
        DisclosureGroup("Cursor trails") {
          VStack(spacing: 10) {
            Toggle("Show trails", isOn: m.trails).frame(maxWidth: .infinity, alignment: .leading)
            slider("Thickness", m.thickness, 0.1...4)
            slider("Glow", m.glow, 0...4)
            slider("Lifetime", m.lifetime, 0.1...4)
            HStack {
              Toggle(
                "Override colour",
                isOn: Binding(
                  get: { draft.edits.motion.colour != nil },
                  set: { draft.edits.motion.colour = $0 ? .white : nil }))
              Spacer()
              if let colour = Binding(m.colour) { picker("Trail colour", colour) }
            }
          }.padding(.top, 10)
        }.padding(7)
      }
    }
    if draft.hasParticles {
      GroupBox {
        DisclosureGroup("Particles") {
          VStack(spacing: 10) {
            slider("Density", m.density, 0...4)
            slider("Size", m.size, 0.1...4)
            slider("Speed", m.speed, 0...4)
          }.padding(.top, 10)
        }.padding(7)
      }
    }
    ForEach(draft.controls) { control in effect(control) }
    if draft.controls.isEmpty && !draft.hasParticles && !draft.hasRopes && !draft.hasParallax {
      Text("This scene has no adjustable native effects.").foregroundStyle(.secondary)
    }
    Button("Reset Effects") { draft.edits.motion = .init() }
  }

  private func effect(_ control: EffectStack.Control) -> some View {
    let edit = draft.effect(control.id)
    let kind = control.kind
    return GroupBox {
      HStack(alignment: .firstTextBaseline) {
        DisclosureGroup {
          VStack(spacing: 10) {
            if ![.scroll, .spin, .transform].contains(kind) {
              slider("Strength", edit.strength, 0...4)
            }
            if ![.bloom, .rays].contains(kind) && !(kind == .pulse && control.reactive) {
              slider("Speed", edit.speed, 0...4)
            }
            if [.water, .waves, .flow, .foliage, .scroll, .spin, .transform].contains(kind) {
              slider("Direction", edit.direction, -180...180, 0, unit: "°")
            }
            if kind == .cursorRipple {
              slider("Size", edit.size, 0.1...4)
              slider("Decay", edit.decay, 0...4)
            }
            if kind == .bloom || kind == .rays {
              slider("Threshold", edit.threshold, -1...1, 0, unit: "")
            }
          }.padding(.top, 10).disabled(!edit.enabled.wrappedValue)
        } label: {
          HStack {
            Text(control.title).fontWeight(.medium)
            Text("Layer \(control.layer+1)").foregroundStyle(.secondary).font(.caption)
            Spacer()
          }
        }
        Toggle(control.title, isOn: edit.enabled).labelsHidden().toggleStyle(.switch).controlSize(
          .small)
      }.padding(7)
    }
  }

  private var presetMenu: some View {
    Menu("Presets") {
      ForEach(presets.keys.sorted(), id: \.self) { name in
        Button(name) { if let data = presets[name] { apply(data) } }
      }
      Divider()
      Button("Save As…") { savePreset() }
      if !presets.isEmpty {
        Menu("Delete Preset") {
          ForEach(presets.keys.sorted(), id: \.self) { name in
            Button(name) {
              presets[name] = nil
              defaults.set(presets, forKey: presetsKey)
            }
          }
        }
      }
      Divider()
      Button("Import & Apply…") { loadFile() }
      Button("Export Current…") { exportFile() }
    }
  }

  private func apply(_ data: Data) {
    do { draft.edits = try Appearance.decode(data) } catch {
      self.error = error.localizedDescription
    }
  }

  private func savePreset() {
    let alert = NSAlert()
    alert.messageText = "Save appearance preset"
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.placeholderString = "Preset name"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 64, presets[name] == nil, presets.count < 32 else {
      error = "Use a unique name of 1–64 characters. You can save up to 32 presets."
      return
    }
    do {
      presets[name] = try draft.edits.encoded()
      defaults.set(presets, forKey: presetsKey)
    } catch { self.error = error.localizedDescription }
  }

  private func loadFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let file = try FileHandle(forReadingFrom: url)
      defer { try? file.close() }
      apply(try file.read(upToCount: Appearance.byteLimit + 1) ?? Data())
    } catch { self.error = error.localizedDescription }
  }

  private func exportFile() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Appearance.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do { try draft.edits.encoded().write(to: url, options: .atomic) } catch {
      self.error = error.localizedDescription
    }
  }
}

private struct ColourTargets: View {
  let items: [Wallpaper]
  let apply: ([URL]) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var selection = Set<String>()
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Copy colours").font(.title2.bold())
      Text(
        "Replace colour adjustments on the selected wallpapers. Position and effects stay unchanged."
      )
      .foregroundStyle(.secondary)
      List(items) { item in
        Toggle(
          isOn: Binding(
            get: { selection.contains(item.id) },
            set: { checked in
              if checked { selection.insert(item.id) } else { selection.remove(item.id) }
            })
        ) {
          VStack(alignment: .leading) {
            Text(verbatim: item.title).lineLimit(1)
            Text(verbatim: item.url.path).font(.caption).foregroundStyle(.secondary)
              .lineLimit(1).truncationMode(.middle)
          }
        }
      }
      if items.isEmpty { Text("No other wallpapers in the library.") }
      HStack {
        Button("Select All") { selection = Set(items.map(\.id)) }
        Spacer()
        Button("Cancel") { dismiss() }
        Button("Copy to \(selection.count)") {
          apply(items.filter { selection.contains($0.id) }.map(\.url))
          dismiss()
        }.disabled(selection.isEmpty).buttonStyle(.borderedProminent)
      }
    }.padding(20).frame(width: 440, height: 440)
  }
}
