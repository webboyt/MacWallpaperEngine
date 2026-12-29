import AVFoundation
import SwiftUI

struct Compatibility {
  enum Status: String, CaseIterable {
    case compatible = "Compatible"
    case partial = "Partial"
    case unsupported = "Unsupported"
    case unknown = "Unknown"
  }

  let status: Status
  var supported: [String] = []
  var missing: [String] = []
  var note = ""

  // Run outside the main actor. Never instantiate a browser or decode scene textures here.
  static func inspect(_ item: Wallpaper) async -> Compatibility {
    do {
      if item.demo {
        return Compatibility(status: .compatible, supported: ["Built-in web wallpaper"])
      }
      if item.type == "Video" {
        guard let file = item.movie, FileManager.default.isReadableFile(atPath: file.path) else {
          return Compatibility(status: .unsupported, missing: ["Missing or invalid movie file"])
        }
        let asset = AVURLAsset(url: file)
        guard try await asset.load(.isPlayable),
          try await !asset.loadTracks(withMediaType: .video).isEmpty
        else {
          return Compatibility(status: .unsupported, missing: ["No playable video track"])
        }
        return Compatibility(
          status: .compatible, supported: ["Playable video track", "Muted looping"])
      }
      let info = try json(Data(contentsOf: localFile("project.json", in: item.url)))
      let name = info["file"] as? String ?? "scene.json"
      switch item.type {
      case "Web":
        let file = try localFile(name, in: item.url)
        guard FileManager.default.isReadableFile(atPath: file.path) else {
          return Compatibility(status: .unsupported, missing: ["Missing web entry file"])
        }
        var support = ["Local web entry found"]
        if !WallpaperSettings(info).fields.isEmpty { support.append("Wallpaper settings") }
        return Compatibility(
          status: .unknown, supported: support,
          note:
            "Scripts and dependencies can only be verified during playback. Mouse input is optional."
        )
      case "Scene":
        let assets = try Assets(item.url)
        let scene = try json(assets.read(name, limit: 16 << 20))
        return analyze(scene, assets, manifest: info)
      default:
        return Compatibility(
          status: .unsupported, missing: ["Unsupported project type: \(item.type)"])
      }
    } catch {
      return Compatibility(status: .unknown, note: error.localizedDescription)
    }
  }

  static func analyze(_ rawScene: JSON, _ assets: Assets, manifest: JSON = [:]) -> Compatibility {
    let settings = WallpaperSettings(manifest, scene: rawScene)
    let scene = settings.resolve(rawScene)
    let general = scene["general"] as? JSON
    var supported = Set<String>()
    if !settings.fields.isEmpty { supported.insert("Wallpaper settings") }
    var missing = Set<String>()
    var incomplete = false
    var layers = 0
    var approximate = false
    var audio = false
    var hasOverlay = false
    if value(general?["bloom"]) as? Bool == true {
      supported.insert("Bloom (per image)")
      approximate = true
    }
    var scriptBudget = 128
    func inspectScripts(_ node: Any, depth: Int = 0, recognized: Bool = false) {
      guard depth < 16 else {
        incomplete = true
        return
      }
      if let dict = node as? JSON {
        if (!recognized && dict["script"] is String) || dict["scripts"] != nil {
          missing.insert("SceneScript")
        }
        for (key, child) in dict {
          let parsed =
            (depth == 2 && dict["image"] is String && scriptBudget > 0
              && SceneScript.keys.contains(key) && SceneScript(child, key: key) != nil)
          let clock = depth == 2 && key == "text" && SceneClock.recognizes(dict)
          if parsed {
            scriptBudget -= 1
            supported.insert("SceneScript (limited)")
            approximate = true
          }
          inspectScripts(child, depth: depth + 1, recognized: parsed || clock)
        }
      } else if let array = node as? [Any] {
        for child in array { inspectScripts(child, depth: depth + 1) }
      }
    }
    inspectScripts(scene)
    for object in scene["objects"] as? [JSON] ?? [] {
      if Task.isCancelled { return Compatibility(status: .unknown) }
      if value(object["visible"]) as? Bool == false
        && SceneScript(object["visible"], key: "visible") == nil
      {
        continue
      }
      if !(object["image"] is String), SceneClock.recognizes(object) {
        hasOverlay = true
        supported.insert("Local clock (approximate)")
        approximate = true
        continue
      }
      if !(object["image"] is String),
        let group = ParticleGroup(object, assets: assets, preview: true)
      {
        if group.missingLargeSprite {
          missing.insert("Missing large particle textures (skipped)")
          continue
        }
        if group.downpour {
          supported.insert(
            group.requiresRefraction
              ? "Rain without refraction (approximate)" : "Rain streaks (approximate)")
        } else if group.requiresRefraction {
          missing.insert("Particle refraction (skipped)")
          continue
        }
        hasOverlay = true
        if group.rope && group.emitters.contains(where: group.tracks) {
          supported.insert("Curved particle trail (approximate)")
        }
        supported.insert(
          group.emitters.contains(where: group.tracks)
            ? "Cursor trail (approximate)" : "Particles (approximate)")
        approximate = true
        continue
      }
      if !(object["image"] is String), let light = object["light"], !(light is NSNull) {
        hasOverlay = true
        supported.insert("Radial light (approximate)")
        approximate = true
        continue
      }
      var count = 0
      for effect in object["effects"] as? [JSON] ?? [] {
        if value(effect["visible"]) as? Bool == false { continue }
        if let known = SceneEffect(effect, assets: assets), object["image"] is String {
          count += 1
          if count > SceneEffect.limit {
            missing.insert("More than \(SceneEffect.limit) effects on one layer")
          } else if let mask = known.mask, (try? assets.contains(mask)) != true {
            missing.insert("Missing mask: \(known.name)")
          } else {
            supported.insert("Metal approximation: \(known.name)")
            approximate = true
            if known.reactive { audio = true }
            if known.frequencies != nil { supported.insert("Pulse frequency bands (opt-in)") }
            if known.kind == .iris { supported.insert("Timed iris movement") }
            if known.kind == .cursorRipple && known.parameters[0].y > 0 {
              supported.insert("Pointer wake (approximate)")
            }
          }
          continue
        }
        let path = effect["file"] as? String ?? effect["name"] as? String ?? "unnamed"
        missing.insert("Effect: \(path.prefix(100))")
      }
      guard let model = object["image"] as? String else {
        let types = [
          "particle": "Particles", "sound": "Scene audio", "text": "Text",
          "light": "Lighting", "model": "3D models", "video": "Embedded video",
        ]
        missing.insert(
          types.first { object[$0.key] != nil && !(object[$0.key] is NSNull) }?.value
            ?? "Unrecognized scene object")
        continue
      }
      do {
        let base = try Scene.baseTexture(model, assets, limit: 2 << 20)
        if let puppet = base.puppet {
          if Puppet.load(puppet, object: object, assets: assets) != nil {
            supported.insert("2D skeletal animation (one clip)")
            approximate = true
            if count > 0 { missing.insert("Effects on puppet layers") }
          } else {
            missing.insert("Puppet animation")
          }
        } else if let animations = object["animationlayers"] as? [Any], !animations.isEmpty {
          missing.insert("Animation layers")
        }
        if base.extraPasses { missing.insert("Additional material passes or textures") }
        if let shader = base.shader, shader != "genericimage" {
          missing.insert("Shader: \(shader.prefix(80))")
        }
        guard try assets.contains("materials/\(base.name).tex") else {
          missing.insert("Missing base texture")
          continue
        }
        layers += 1
        if Scene.mouseDepth(object, general: general) != .zero {
          supported.insert("Mouse parallax")
        }
      } catch {
        incomplete = true
        missing.insert("Unreadable image model or material")
      }
    }
    if layers > 0 {
      supported.insert("Image layers: \(layers)")
    } else if !hasOverlay {
      missing.insert("No usable image layers found")
    }
    if audio {
      supported.insert("System audio level (opt-in)")
    } else if (manifest["general"] as? JSON)?["supportsaudioprocessing"] as? Bool == true {
      missing.insert("Audio response")
    }
    let status: Status =
      layers == 0 && !hasOverlay
      ? (incomplete ? .unknown : .unsupported)
      : !missing.isEmpty || approximate ? .partial : incomplete ? .unknown : .compatible
    let note =
      approximate
      ? "Approximate rendering. Only a subset of SceneScript is supported. Custom shaders and advanced physics are unavailable."
      : status == .partial
        ? "Missing effects or layers may leave this scene looking static."
        : "Based on scene metadata. Texture decoding and final animation are unverified."
    return Compatibility(
      status: status, supported: supported.sorted(), missing: missing.sorted(),
      note: note)
  }
}

struct CompatibilityBadge: View {
  let report: Compatibility
  @State private var expanded = false

  private var style: (String, Color) {
    switch report.status {
    case .compatible: return ("checkmark.circle.fill", .green)
    case .partial: return ("exclamationmark.triangle.fill", .yellow)
    case .unsupported: return ("xmark.circle.fill", .red)
    case .unknown: return ("questionmark.circle.fill", .secondary)
    }
  }

  var body: some View {
    Button {
      expanded.toggle()
    } label: {
      HStack(spacing: 4) {
        Image(systemName: style.0).foregroundStyle(style.1)
        Text(report.status.rawValue)
        Image(systemName: "info.circle").foregroundStyle(.secondary)
      }.font(.caption)
    }
    .buttonStyle(.plain).help("Show compatibility details")
    .popover(isPresented: $expanded) {
      VStack(alignment: .leading, spacing: 10) {
        Text(report.status.rawValue).font(.headline)
        ScrollView {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(report.supported, id: \.self) { feature in
              Label(feature, systemImage: "checkmark.circle").foregroundStyle(.green)
            }
            if !report.missing.isEmpty {
              Text("Unavailable").bold()
              ForEach(report.missing, id: \.self) { feature in
                Label(feature, systemImage: "minus.circle")
              }
            }
            if !report.note.isEmpty { Text(report.note).foregroundStyle(.secondary) }
          }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }.frame(maxHeight: 220)
      }.padding().frame(width: 300)
    }
  }
}
