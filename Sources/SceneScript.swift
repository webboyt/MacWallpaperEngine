import AppKit

@MainActor
final class ScriptLayer {
  private let layer: CALayer
  private let scripts: [String: SceneScript]
  private let continuous: Bool
  private let properties: JSON
  private let size: CGSize
  private let scale: CGFloat
  private let depth: CGPoint
  private var values: [String: [Double]]
  private var lastTime: Double?
  private var lastCursor: CGPoint?
  private var inside = false

  init(
    _ layer: CALayer, item: Scene.Item, properties: JSON, size: CGSize, scale: CGFloat,
    depth: CGPoint
  ) {
    self.layer = layer
    self.scripts = item.scripts
    continuous = item.scripts.values.contains { $0.handlers["update"] != nil }
    self.properties = properties
    self.size = size
    self.scale = scale
    self.depth = depth
    let obj = item.object
    func triple(_ key: String, _ fallback: [CGFloat]) -> [Double] {
      let v = vector(obj[key], Array(fallback.prefix(2)))
      return [Double(v[0]), Double(v[1]), Double(v.count > 2 ? v[2] : fallback[2])]
    }
    values = [
      "origin": triple("origin", [size.width / 2, size.height / 2, 0]),
      "scale": triple("scale", [1, 1, 1]), "angles": triple("angles", [0, 0, 0]),
      "alpha": [Double(layer.opacity)],
      "visible": [value(obj["visible"]) as? Bool == false ? 0 : 1],
    ]
  }

  func update(_ mouse: CGPoint?, root: CALayer, time: Double) {
    let center = CGPoint(x: root.bounds.midX, y: root.bounds.midY)
    let cursor = mouse ?? lastCursor ?? center
    let world = CGPoint(
      x: (cursor.x - center.x) / scale + size.width / 2,
      y: (cursor.y - center.y) / scale + size.height / 2)
    let hit = mouse.map { layer.bounds.contains(layer.convert($0, from: root)) } ?? false
    if !continuous && lastTime != nil && mouse == lastCursor && inside == hit {
      lastTime = time
      return
    }
    var events = lastTime == nil ? ["init", "applyUserProperties"] : []
    if hit != inside { events.append(hit ? "cursorEnter" : "cursorLeave") }
    if hit && mouse != lastCursor { events.append("cursorMove") }
    events.append("update")
    for (key, script) in scripts {
      for event in events {
        guard let handler = script.handlers[event], let v = values[key] else { continue }
        let next = handler(
          .init(
            value: v, time: time, delta: min(0.1, max(0, time - (lastTime ?? time))),
            cursor: world, size: size, properties: properties))
        if next.allSatisfy({ $0.isFinite && abs($0) < 1e7 }) { values[key] = next }
      }
    }
    inside = hit
    lastCursor = mouse
    lastTime = time
    let pos = values["origin"]!
    let zoom = values["scale"]!
    let point = mouse.flatMap { Desktop.normalized($0, in: root.bounds) }
    layer.position = CGPoint(
      x: center.x + (CGFloat(pos[0]) - size.width / 2) * scale - ((point?.x ?? 0.5) - 0.5) * 32
        * depth.x,
      y: center.y + (CGFloat(pos[1]) - size.height / 2) * scale - ((point?.y ?? 0.5) - 0.5) * 32
        * depth.y)
    layer.setAffineTransform(
      CGAffineTransform(rotationAngle: values["angles"]![2])
        .scaledBy(x: min(100, max(-100, zoom[0])), y: min(100, max(-100, zoom[1]))))
    layer.opacity = Float(min(1, max(0, values["alpha"]![0])))
    layer.isHidden = values["visible"]![0] == 0
  }
}

// Parse a finite SceneScript subset into native expressions. No JS runtime,
// dynamic calls, arbitrary member access, loops or project code execution.
struct SceneScript {
  struct Frame {
    var value: [Double]
    let time: Double
    let delta: Double
    let cursor: CGPoint
    let size: CGSize
    let properties: JSON
  }
  typealias Scalar = (Frame) -> Double
  typealias Expression = (Frame) -> [Double]
  static let keys = ["visible", "alpha", "origin", "scale", "angles"]
  let handlers: [String: Expression]

  init?(_ raw: Any?, key: String) {
    guard let source = (raw as? JSON)?["script"] as? String, source.utf8.count <= 8192,
      var parser = Parser(source, key: key), let handlers = try? parser.program(), !handlers.isEmpty
    else { return nil }
    self.handlers = handlers
  }

  private struct Parser {
    enum Invalid: Error { case syntax }
    let tokens: [String]
    let key: String
    var index = 0
    var token: String { index < tokens.count ? tokens[index] : "" }
    static let lexer = try! NSRegularExpression(
      pattern:
        #"(?s)\s+|//[^\n]*|/\*.*?\*/|'use strict'|"use strict"|[a-zA-Z_$][a-zA-Z_$0-9]*(?:\.[a-zA-Z_$][a-zA-Z_$0-9]*)*|(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?|===|!==|==|!=|>=|<=|&&|\|\||[-+*/%<>(){},;=!:?]"#
    )
    init?(_ source: String, key: String) {
      let text = source as NSString
      var list = [String]()
      var end = 0
      for match in Self.lexer.matches(in: source, range: NSRange(location: 0, length: text.length))
      {
        guard match.range.location == end, list.count < 256 else { return nil }
        end = NSMaxRange(match.range)
        let part = text.substring(with: match.range)
        if !part.hasPrefix("//") && !part.hasPrefix("/*") && part.first?.isWhitespace != true {
          list.append(part)
        }
      }
      guard end == text.length else { return nil }
      tokens = list
      self.key = key
    }
    mutating func take(_ s: String) -> Bool {
      guard token == s else { return false }
      index += 1
      return true
    }
    mutating func require(_ s: String) throws {
      guard take(s) else { throw Invalid.syntax }
    }
    mutating func program() throws -> [String: Expression] {
      var result = [String: Expression]()
      if take("'use strict'") || take("\"use strict\"") { _ = take(";") }
      while !token.isEmpty {
        _ = take("export")
        try require("function")
        let event = token
        guard
          ["init", "update", "applyUserProperties", "cursorEnter", "cursorLeave", "cursorMove"]
            .contains(event),
          result[event] == nil
        else { throw Invalid.syntax }
        index += 1
        try require("(")
        if ["value", "event", "changedUserProperties", "properties"].contains(token) { index += 1 }
        try require(")")
        try require("{")
        if take("if") {
          try require("(")
          let test = try expression()
          try require(")")
          try require("{")
          let yes = try statement()
          try require("}")
          try require("else")
          try require("{")
          let no = try statement()
          try require("}")
          result[event] = { f in test(f) != 0 ? yes(f) : no(f) }
        } else {
          result[event] = try statement()
        }
        try require("}")
      }
      return result
    }
    mutating func statement() throws -> Expression {
      let result: Expression
      var component: Int?
      if !take("return") {
        if let i = ["value.x", "value.y", "value.z"].firstIndex(of: token) {
          component = i
          index += 1
        } else if !take("thisLayer." + key) && !take("thisObject." + key) {
          throw Invalid.syntax
        }
        try require("=")
      }
      let vector = ["origin", "angles", "scale"].contains(key)
      if vector && (token == "value" || token == "input.cursorWorldPosition") {
        let cursor = token != "value"
        index += 1
        result = { f in cursor ? [f.cursor.x, f.cursor.y, f.value[2]] : f.value }
      } else if vector && (take("new") || token == "Vec3") {
        try require("Vec3")
        try require("(")
        let x = try expression()
        try require(",")
        let y = try expression()
        try require(",")
        let z = try expression()
        try require(")")
        result = { [x($0), y($0), z($0)] }
      } else {
        guard !vector || component != nil else { throw Invalid.syntax }
        let scalar = try expression()
        if let component, vector {
          try require(";")
          try require("return")
          try require("value")
          result = { f in
            var v = f.value
            v[component] = scalar(f)
            return v
          }
        } else {
          guard component == nil else { throw Invalid.syntax }
          result = { [scalar($0)] }
        }
      }
      _ = take(";")
      return result
    }
    static let precedence = [
      "||": 1, "&&": 2, "==": 3, "===": 3, "!=": 3, "!==": 3, "<": 4, ">": 4, "<=": 4, ">=": 4,
      "+": 5, "-": 5, "*": 6, "/": 6, "%": 6,
    ]
    mutating func expression(_ minimum: Int = 0, _ depth: Int = 0) throws -> Scalar {
      guard depth < 24 else { throw Invalid.syntax }
      let name = token
      index += 1
      var lhs: Scalar
      if let n = Double(name), n.isFinite {
        lhs = { _ in n }
      } else if name == "(" {
        lhs = try expression(0, depth + 1)
        try require(")")
      } else if name == "-" || name == "!" {
        let a = try expression(7, depth + 1)
        lhs = { name == "-" ? -a($0) : (a($0) == 0 ? 1 : 0) }
      } else if ["Math.sin", "Math.cos", "Math.abs", "Math.min", "Math.max"].contains(name) {
        try require("(")
        let a = try expression(0, depth + 1)
        if name == "Math.min" || name == "Math.max" {
          try require(",")
          let b = try expression(0, depth + 1)
          lhs = { name == "Math.min" ? min(a($0), b($0)) : max(a($0), b($0)) }
        } else {
          lhs = { name == "Math.sin" ? sin(a($0)) : name == "Math.cos" ? cos(a($0)) : abs(a($0)) }
        }
        try require(")")
      } else {
        switch name {
        case "true": lhs = { _ in 1 }
        case "false": lhs = { _ in 0 }
        case "Math.PI": lhs = { _ in .pi }
        case "engine.runtime": lhs = { $0.time }
        case "engine.frametime": lhs = { $0.delta }
        case "engine.canvasSize.x": lhs = { $0.size.width }
        case "engine.canvasSize.y": lhs = { $0.size.height }
        case "input.cursorWorldPosition.x", "event.worldPosition.x": lhs = { $0.cursor.x }
        case "input.cursorWorldPosition.y", "event.worldPosition.y": lhs = { $0.cursor.y }
        case "value", "value.x": lhs = { $0.value[0] }
        case "value.y", "value.z":
          guard ["origin", "angles", "scale"].contains(key) else { throw Invalid.syntax }
          lhs = { $0.value[name == "value.y" ? 1 : 2] }
        default:
          guard name.hasPrefix("engine.userProperties.") else { throw Invalid.syntax }
          let property = String(name.dropFirst("engine.userProperties.".count))
          lhs = { f in
            let v = f.properties[property]
            return (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "") ?? .nan
          }
        }
      }
      while let p = Self.precedence[token], p >= minimum {
        let op = token
        let a = lhs
        index += 1
        let b = try expression(p + 1, depth + 1)
        lhs = { f in
          let x = a(f)
          let y = b(f)
          guard x.isFinite && y.isFinite else { return .nan }
          switch op {
          case "+": return x + y
          case "-": return x - y
          case "*": return x * y
          case "/": return x / y
          case "%": return x.truncatingRemainder(dividingBy: y)
          case "==", "===": return x == y ? 1 : 0
          case "!=", "!==": return x != y ? 1 : 0
          case "<": return x < y ? 1 : 0
          case ">": return x > y ? 1 : 0
          case "<=": return x <= y ? 1 : 0
          case ">=": return x >= y ? 1 : 0
          case "&&": return x != 0 && y != 0 ? 1 : 0
          default: return x != 0 || y != 0 ? 1 : 0
          }
        }
      }
      if minimum == 0 && take("?") {
        let condition = lhs
        let yes = try expression(0, depth + 1)
        try require(":")
        let no = try expression(0, depth + 1)
        lhs = { f in condition(f) != 0 ? yes(f) : no(f) }
      }
      return lhs
    }
  }
}
