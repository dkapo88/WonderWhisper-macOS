import Foundation

/// A JSON value for the MCP server's requests and replies. Parsing refuses deep nesting before
/// Foundation sees the bytes, and serialising writes object keys in sorted order so replies are
/// deterministic.
indirect enum MCPJSON: Equatable, Sendable {
  case null
  case bool(Bool)
  case int(Int64)
  case double(Double)
  case string(String)
  case array([MCPJSON])
  case object([String: MCPJSON])

  enum ParseError: Error, Equatable {
    case tooDeep
    case invalid
  }

  /// Nesting allowed in a request. MCP requests are a few levels deep.
  static let maximumDepth = 32

  static func parse(_ data: Data, maximumDepth: Int = maximumDepth) throws -> MCPJSON {
    guard nestingDepth(of: data) <= maximumDepth else { throw ParseError.tooDeep }
    let object: Any
    do {
      object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    } catch {
      throw ParseError.invalid
    }
    return try convert(object)
  }

  /// The deepest `[`/`{` nesting outside strings, counted without building anything.
  static func nestingDepth(of data: Data) -> Int {
    var depth = 0
    var deepest = 0
    var inString = false
    var escaped = false
    for byte in data {
      if inString {
        if escaped {
          escaped = false
        } else if byte == UInt8(ascii: "\\") {
          escaped = true
        } else if byte == UInt8(ascii: "\"") {
          inString = false
        }
        continue
      }
      switch byte {
      case UInt8(ascii: "\""):
        inString = true
      case UInt8(ascii: "["), UInt8(ascii: "{"):
        depth += 1
        deepest = max(deepest, depth)
      case UInt8(ascii: "]"), UInt8(ascii: "}"):
        depth -= 1
      default:
        break
      }
    }
    return deepest
  }

  private static func convert(_ value: Any) throws -> MCPJSON {
    switch value {
    case is NSNull:
      return .null
    case let string as String:
      return .string(string)
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        return .bool(number.boolValue)
      }
      let type = String(cString: number.objCType)
      if ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(type) {
        return .int(number.int64Value)
      }
      let double = number.doubleValue
      if double.rounded() == double, abs(double) < 9_007_199_254_740_992 {
        return .int(Int64(double))
      }
      return .double(double)
    case let array as [Any]:
      return .array(try array.map(convert))
    case let dictionary as [String: Any]:
      var object: [String: MCPJSON] = [:]
      for (key, element) in dictionary {
        object[key] = try convert(element)
      }
      return .object(object)
    default:
      throw ParseError.invalid
    }
  }

  // MARK: - Access

  subscript(key: String) -> MCPJSON? {
    guard case let .object(object) = self else { return nil }
    return object[key]
  }

  var stringValue: String? {
    if case let .string(value) = self { return value }
    return nil
  }

  var intValue: Int64? {
    if case let .int(value) = self { return value }
    return nil
  }

  var boolValue: Bool? {
    if case let .bool(value) = self { return value }
    return nil
  }

  var objectValue: [String: MCPJSON]? {
    if case let .object(value) = self { return value }
    return nil
  }

  var arrayValue: [MCPJSON]? {
    if case let .array(value) = self { return value }
    return nil
  }

  // MARK: - Serialising

  var data: Data {
    var output = ""
    write(into: &output)
    return Data(output.utf8)
  }

  var serialized: String {
    var output = ""
    write(into: &output)
    return output
  }

  private func write(into output: inout String) {
    switch self {
    case .null:
      output += "null"
    case let .bool(value):
      output += value ? "true" : "false"
    case let .int(value):
      output += String(value)
    case let .double(value):
      output += value.isFinite ? String(value) : "null"
    case let .string(value):
      Self.writeString(value, into: &output)
    case let .array(elements):
      output += "["
      for (offset, element) in elements.enumerated() {
        if offset > 0 { output += "," }
        element.write(into: &output)
      }
      output += "]"
    case let .object(members):
      output += "{"
      for (offset, key) in members.keys.sorted().enumerated() {
        if offset > 0 { output += "," }
        Self.writeString(key, into: &output)
        output += ":"
        members[key]?.write(into: &output)
      }
      output += "}"
    }
  }

  private static func writeString(_ value: String, into output: inout String) {
    output += "\""
    for scalar in value.unicodeScalars {
      switch scalar {
      case "\"": output += "\\\""
      case "\\": output += "\\\\"
      case "\n": output += "\\n"
      case "\r": output += "\\r"
      case "\t": output += "\\t"
      case "\u{08}": output += "\\b"
      case "\u{0C}": output += "\\f"
      case "\u{2028}": output += "\\u2028"
      case "\u{2029}": output += "\\u2029"
      default:
        if scalar.value < 0x20 {
          let hex = String(scalar.value, radix: 16)
          output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
        } else {
          output.unicodeScalars.append(scalar)
        }
      }
    }
    output += "\""
  }
}

extension MCPJSON: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
  ExpressibleByIntegerLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
  init(stringLiteral value: String) { self = .string(value) }
  init(booleanLiteral value: Bool) { self = .bool(value) }
  init(integerLiteral value: Int64) { self = .int(value) }
  init(arrayLiteral elements: MCPJSON...) { self = .array(elements) }
  init(dictionaryLiteral elements: (String, MCPJSON)...) {
    self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
  }
}
