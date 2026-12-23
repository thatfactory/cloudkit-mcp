import Foundation

/// JSON values with distinct scalar kinds and explicit absence for optional provider fields.
enum JSON: Sendable, Hashable, Codable, ExpressibleByStringLiteral, ExpressibleByDictionaryLiteral,
    ExpressibleByArrayLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral
{
    case array([JSON])
    case bool(Bool)
    case integer(Int)
    case missing
    case null
    case number(Double)
    case object([String: JSON])
    case string(String)

    init(stringLiteral value: String) { self = .string(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .integer(value) }
    init(arrayLiteral elements: JSON...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSON)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements.filter { $0.1 != .missing }))
    }

    /// Keep booleans distinct from numeric flags and integers distinct from fractions.
    init(from decoder: any Decoder) throws {
        guard decoder.codingPath.count < 64 else { throw Failure.malformed }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self), value.isFinite {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSON].self))
        }
    }

    /// An absent value must never leak as a null payload or cursor.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .array(let array): try container.encode(array)
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .missing: throw Failure.malformed
        case .null: try container.encodeNil()
        case .number(let value): try container.encode(value)
        case .object(let fields): try container.encode(fields)
        case .string(let value): try container.encode(value)
        }
    }

    var text: String? {
        if case .string(let value) = self { return value }
        return nil
    }
    var int: Int? {
        if case .integer(let value) = self { return value }
        return nil
    }
    var fields: [String: JSON]? {
        if case .object(let fields) = self { return fields }
        return nil
    }
    var values: [JSON]? {
        if case .array(let values) = self { return values }
        return nil
    }
    var strings: [String] { values?.compactMap(\.text) ?? [] }
    subscript(key: String) -> JSON {
        get { fields?[key] ?? .missing }
        set {
            var object = fields ?? [:]
            object[key] = newValue == .missing ? nil : newValue
            self = .object(object)
        }
    }

    /// Count UTF-16 code units to match legacy limits.
    func bounded(_ maximum: Int) -> Bool {
        guard let text else { return false }
        return !text.isEmpty && text.utf16.count <= maximum
    }

    /// Match a complete identifier or timestamp without accepting a trailing newline.
    func matches(_ pattern: String) -> Bool {
        guard let text else { return false }
        return text.range(of: pattern, options: .regularExpression) == text.startIndex..<text.endIndex
    }

    /// Reject unknown fields in credential and policy documents.
    func only(_ keys: Set<String>) -> Bool {
        guard let fields else { return false }
        return Set(fields.keys).isSubset(of: keys)
    }

    /// Produce stable bytes for handle contexts, request signatures and public output.
    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Parse a bounded JSON document.
    static func parse(_ data: Data) throws -> JSON {
        try JSONDecoder().decode(JSON.self, from: data)
    }
}
