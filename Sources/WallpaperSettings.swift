import SwiftUI

struct WallpaperSettings {
  struct Field: Identifiable {
    let id: String
    let title: String
    let type: String
    let data: JSON
    let options: [JSON]
    var lower: Double { Double(number(data["min"], 0, -1e7...1e7)) }
    var upper: Double { Double(number(data["max"], 100, -1e7...1e7)) }
    var step: Double {
      Double(number(data["step"], data["fraction"] as? Bool == true ? 0.01 : 1, 0.000001...1e7))
    }

    func validated(_ raw: Any?) -> Any? {
      switch type {
      case "bool": return raw as? Bool
      case "slider":
        guard let n = raw as? NSNumber, n.doubleValue.isFinite, upper > lower else { return nil }
        return min(upper, max(lower, n.doubleValue))
      case "combo":
        guard let raw else { return nil }
        return options.first { String(describing: $0["value"]!) == String(describing: raw) }?[
          "value"]
      case "textinput": return (raw as? String).map { String($0.prefix(2048)) }
      case "color":
        let rgb = vector(raw, [-1, -1, -1])
        guard rgb.prefix(3).allSatisfy({ (0...1).contains($0) }) else { return nil }
        return raw as? String
      default: return nil
      }
    }
  }

  let fields: [Field]
  let properties: JSON
  let values: JSON
  let overrides: JSON

  // Scene controls only matter when a binding or script reads the property.
  // Web pages can access any declared property dynamically.
  private static func references(_ scene: JSON) -> Set<String> {
    var keys = Set<String>()
    func visit(_ raw: Any, _ depth: Int) {
      guard depth < 32 else { return }
      if let node = raw as? JSON {
        if let key = node["user"] as? String ?? (node["user"] as? JSON)?["name"] as? String {
          keys.insert(key)
        }
        if let source = node["script"] as? String, source.utf8.count <= 8192 {
          for part in source.components(separatedBy: "engine.userProperties.").dropFirst() {
            keys.insert(
              String(part.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }))
          }
        }
        for child in node.values { visit(child, depth + 1) }
      } else if let array = raw as? [Any] {
        for child in array { visit(child, depth + 1) }
      }
    }
    visit(scene, 0)
    return keys
  }

  init(_ manifest: JSON, overrides saved: JSON = [:], scene: JSON? = nil) {
    var properties = (manifest["general"] as? JSON)?["properties"] as? JSON ?? [:]
    let references = properties.isEmpty ? nil : scene.map(Self.references)
    var values: JSON = [:]
    var overrides: JSON = [:]
    var fields = [Field]()
    for (key, raw) in properties {
      guard var data = raw as? JSON, let initial = data["value"] else { continue }
      values[key] = initial
      guard references?.contains(key) != false, let type = data["type"] as? String,
        key.utf8.count <= 256
      else { continue }
      let label = String((data["text"] as? String ?? key).prefix(256))
        .replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
      let options = (data["options"] as? [JSON] ?? []).prefix(256).filter {
        $0["value"] is String || $0["value"] is NSNumber
      }
      let field = Field(
        id: key, title: label.isEmpty || label.hasPrefix("ui_") ? key : label,
        type: type, data: data, options: options)
      guard let base = field.validated(initial) else { continue }
      fields.append(field)
      if let v = field.validated(saved[key]), !((v as? NSObject)?.isEqual(base) ?? false) {
        overrides[key] = v
        values[key] = v
        data["value"] = v
        properties[key] = data
      }
    }
    self.fields = fields.sorted {
      (number($0.data["order"], 0), $0.id) < (number($1.data["order"], 0), $1.id)
    }
    self.properties = properties
    self.values = values
    self.overrides = overrides
  }

  // Preserve wrappers so scripts and the original fallback values remain available.
  func resolve(_ scene: JSON) -> JSON {
    guard !values.isEmpty else { return scene }
    func visit(_ node: Any, _ depth: Int) -> Any {
      guard depth < 32 else { return node }
      if let list = node as? [Any] { return list.map { visit($0, depth + 1) } }
      guard let dict = node as? JSON else { return node }
      var result = dict.mapValues { visit($0, depth + 1) }
      let binding = dict["user"] as? JSON
      if let key = dict["user"] as? String ?? binding?["name"] as? String, let v = values[key] {
        if let condition = binding?["condition"] {
          result["value"] = String(describing: v) == String(describing: condition)
        } else {
          result["value"] = v
        }
      }
      return result
    }
    return visit(scene, 0) as? JSON ?? scene
  }
}

@MainActor
final class PropertyDraft: ObservableObject {
  @Published var edits: JSON
  let settings: WallpaperSettings
  init(_ settings: WallpaperSettings) {
    self.settings = settings
    edits = settings.overrides
  }
  func current(_ field: WallpaperSettings.Field) -> Any {
    edits[field.id] ?? field.validated(field.data["value"])!
  }
}

struct PropertyEditor: View {
  @ObservedObject var draft: PropertyDraft
  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 14) {
        ForEach(draft.settings.fields) { field in
          HStack {
            Text(verbatim: field.title).frame(width: 175, alignment: .leading)
            control(field)
          }.help(field.id)
        }
      }.padding(10)
    }
    .frame(width: 480, height: 320)
  }

  @ViewBuilder private func control(_ field: WallpaperSettings.Field) -> some View {
    let v = draft.current(field)
    let key = field.id
    switch field.type {
    case "bool":
      Toggle("", isOn: Binding(get: { v as? Bool ?? false }, set: { draft.edits[key] = $0 }))
        .labelsHidden()
    case "slider":
      let n = (v as? NSNumber)?.doubleValue ?? field.lower
      Slider(
        value: Binding(get: { n }, set: { draft.edits[key] = $0 }), in: field.lower...field.upper,
        step: min(field.step, field.upper - field.lower))
      Text(n.formatted(.number.precision(.fractionLength(0...4)))).monospacedDigit()
    case "combo":
      Picker(
        "",
        selection: Binding(
          get: { String(describing: v) }, set: { draft.edits[key] = field.validated($0) })
      ) {
        ForEach(field.options.indices, id: \.self) { i in
          let option = field.options[i]
          let tag = String(describing: option["value"]!)
          Text(verbatim: option["label"] as? String ?? tag).tag(tag)
        }
      }.labelsHidden()
    case "color":
      let rgb = vector(v, [0, 0, 0])
      ColorPicker(
        "",
        selection: Binding(
          get: { Color(red: rgb[0], green: rgb[1], blue: rgb[2]) },
          set: { color in
            if let c = NSColor(color).usingColorSpace(.sRGB) {
              draft.edits[key] = "\(c.redComponent) \(c.greenComponent) \(c.blueComponent)"
            }
          }), supportsOpacity: false
      ).labelsHidden()
    default:
      TextField(
        "",
        text: Binding(
          get: { v as? String ?? "" }, set: { draft.edits[key] = String($0.prefix(2048)) }))
    }
  }
}
