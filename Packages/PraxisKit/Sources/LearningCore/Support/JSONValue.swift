import Foundation

/// A minimal JSON value, so `LearningCore` can describe event payloads and undo snapshots
/// without importing anything beyond `Foundation`.
public enum JSONValue: Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self)   { self = .bool(v) }
        else if let v = try? c.decode(Int64.self)  { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unrecognised JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null:            try c.encodeNil()
        case .bool(let v):     try c.encode(v)
        case .int(let v):      try c.encode(v)
        case .double(let v):   try c.encode(v)
        case .string(let v):   try c.encode(v)
        case .array(let v):    try c.encode(v)
        case .object(let v):   try c.encode(v)
        }
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
                     ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral {
    public init(stringLiteral value: String)  { self = .string(value) }
    public init(integerLiteral value: Int64)  { self = .int(value) }
    public init(floatLiteral value: Double)   { self = .double(value) }
    public init(booleanLiteral value: Bool)   { self = .bool(value) }
}

public extension JSONValue {
    var stringValue: String? { if case .string(let v) = self { return v }; return nil }
    var intValue: Int64?     { if case .int(let v) = self { return v };    return nil }
    var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v):    return Double(v)
        default:             return nil
        }
    }
    var boolValue: Bool?     { if case .bool(let v) = self { return v };   return nil }
}
