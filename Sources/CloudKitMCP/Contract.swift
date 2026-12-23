import Foundation

/// Read validated startup and MCP contracts from the packaged SwiftPM bundle.
enum Contract {
    /// Resolve only constant resource names selected by the connector.
    static func bytes(_ filename: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "resources") else {
            throw Failure.malformed
        }
        return try Data(contentsOf: url)
    }

    /// Read a static JSON contract.
    static func document(_ filename: String) throws -> JSON { try JSON.parse(bytes(filename)) }

    /// Validate the schema subset used by the bundled profiles and tool inputs.
    static func accepts(_ value: JSON, schema: JSON) -> Bool {
        if schema == [:] { return true }
        for key in ["oneOf", "anyOf"] {
            if let choices = schema[key].values {
                let matches = choices.filter { accepts(value, schema: $0) }.count
                return key == "oneOf" ? matches == 1 : matches > 0
            }
        }
        if schema["const"] != .missing && value != schema["const"] { return false }
        if let choices = schema["enum"].values, !choices.contains(value) { return false }
        switch schema["type"] {
        case "object":
            guard let object = value.fields, let properties = schema["properties"].fields,
                schema["required"].strings.allSatisfy({ object[$0] != nil })
            else { return false }
            return object.allSatisfy { key, item in
                guard let property = properties[key] else { return schema["additionalProperties"] != false }
                return accepts(item, schema: property)
            }
        case "array":
            guard let array = value.values, array.count >= schema["minItems"].int ?? 0,
                array.count <= schema["maxItems"].int ?? Int.max,
                schema["uniqueItems"] != true || array.count == Set(array).count
            else { return false }
            return array.allSatisfy { accepts($0, schema: schema["items"]) }
        case "string":
            guard let count = value.text?.utf16.count, count >= schema["minLength"].int ?? 0,
                count <= schema["maxLength"].int ?? Int.max
            else { return false }
            return schema["pattern"].text.map { value.matches($0) } ?? true
        case "boolean": return value == true || value == false
        case "integer":
            guard let number = value.int else { return false }
            return number >= schema["minimum"].int ?? Int.min && number <= schema["maximum"].int ?? Int.max
        case "number":
            if case .number(let number) = value { return number.isFinite && abs(number) <= 9_007_199_254_740_991 }
            if let number = value.int { return number.magnitude <= 9_007_199_254_740_991 }
            return false
        default: return schema["enum"] != .missing || schema["const"] != .missing
        }
    }
}
