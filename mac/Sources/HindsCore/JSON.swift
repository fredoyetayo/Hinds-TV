import Foundation

// Portals are inconsistent about types ("1" vs 1 vs true, numbers as strings, nulls), so every
// accessor is tolerant and returns nil/false instead of throwing.

public typealias JSONObject = [String: Any]

func jsonText(_ value: Any?) -> String? {
    switch value {
    case let s as String: return s
    case let n as NSNumber:
        if isJSONBool(n) { return n.boolValue ? "true" : "false" }
        return n.stringValue
    default: return nil
    }
}

func isJSONBool(_ n: NSNumber) -> Bool {
    CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID()
}

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String? {
        guard let t = jsonText(self[key])?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    func int(_ key: String) -> Int? {
        guard let t = jsonText(self[key])?.trimmingCharacters(in: .whitespaces) else { return nil }
        return Int(t) ?? Double(t).flatMap { $0.isFinite ? Int($0) : nil }
    }

    func int64(_ key: String) -> Int64? {
        guard let t = jsonText(self[key])?.trimmingCharacters(in: .whitespaces) else { return nil }
        return Int64(t) ?? Double(t).flatMap { $0.isFinite ? Int64($0) : nil }
    }

    func flag(_ key: String) -> Bool {
        switch jsonText(self[key])?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "1", "true", "yes", "on": return true
        default: return false
        }
    }

    /// `[1,2,3]`, `["1","2"]` or `"1,2,3"` → ints; anything else → empty.
    func intArray(_ key: String) -> [Int] {
        switch self[key] {
        case let a as [Any]: return a.compactMap { jsonText($0).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
        case let s as String: return s.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        default: return []
        }
    }
}

/// Lists arrive as `[...]`, `{"data":[...]}` or occasionally `{"<id>":{...}}`.
func itemArray(_ value: Any?) -> [JSONObject] {
    switch value {
    case let a as [Any]: return a.compactMap { $0 as? JSONObject }
    case let o as JSONObject:
        if let data = o["data"] as? [Any] { return data.compactMap { $0 as? JSONObject } }
        if !o.isEmpty, o.values.allSatisfy({ $0 is JSONObject }) {
            return o.keys.sorted().compactMap { o[$0] as? JSONObject }
        }
        return []
    default: return []
    }
}
