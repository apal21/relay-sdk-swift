import Foundation
import CoreFoundation

struct RelayDiagnostic: Encodable, Sendable {
    let type: String
    let value: JSONValue
    let truncated: Bool

    static func snapshot(_ input: Any?) -> RelayDiagnostic {
        let snapshot = PayloadSnapshot()
        let value = snapshot.walk(input, path: "#", depth: 0)
        var result = RelayDiagnostic(type: input is Error ? "error" : snapshot.kind(input), value: value, truncated: snapshot.truncated)
        if ((try? JSONEncoder().encode(result).count) ?? Int.max) > 32 * 1024 {
            result = RelayDiagnostic(type: result.type, value: .object(["$type": .string("truncated"), "reason": .string("byte-limit")]), truncated: true)
        }
        return result
    }
}

private final class PayloadSnapshot {
    var truncated = false
    private var remaining = 24 * 1024
    private var nodes = 0
    private let started = Date()
    private var seen: [ObjectIdentifier: (path: String, object: AnyObject)] = [:]
    private var full: Bool { remaining < 256 || nodes >= 500 || Date().timeIntervalSince(started) > 0.025 }
    private func marker(_ type: String) -> JSONValue { leaf(.object(["$type": .string(type)])) }
    private func leaf(_ value: JSONValue) -> JSONValue {
        let size = (try? JSONEncoder().encode(value).count) ?? .max
        if size > remaining { truncated = true; remaining = 0; return .object(["$type": .string("truncated")]) }
        remaining -= size
        return value
    }
    private func text(_ value: String, limit: Int = 8192) -> String {
        let bytes = Array(value.utf8.prefix(limit + 1))
        var end = min(bytes.count, limit)
        if bytes.count > limit {
            truncated = true
            while end > 0, bytes[end] & 0xc0 == 0x80 { end -= 1 }
        }
        return String(decoding: bytes.prefix(end), as: UTF8.self)
    }
    private func secret(_ key: String) -> Bool {
        guard key.utf8.prefix(129).count <= 128 else { truncated = true; return true }
        let key = key.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
        return key.hasSuffix("token") || ["password", "passwd", "secret", "authorization", "cookie", "apikey", "privatekey"].contains { key.contains($0) }
    }
    func kind(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "null" }
        if let number = value as? NSNumber { return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number" }
        if value is String { return "string" }
        let name = String(reflecting: Swift.type(of: value))
        return name.hasPrefix("Swift.Array<") ? "array" : "object"
    }
    func walk(_ input: Any?, path: String, depth: Int) -> JSONValue {
        nodes += 1
        guard depth <= 8, !full else { truncated = true; return marker("truncated") }
        guard let value = input, !(value is NSNull) else { return leaf(.null) }
        if let json = value as? JSONValue {
            switch json {
            case .null: return leaf(.null)
            case .string(let string): return leaf(.string(text(string)))
            case .bool(let bool): return leaf(.bool(bool))
            case .number(let number): return number.isFinite ? leaf(.number(number)) : leaf(.object(["$type": .string("number"), "value": .string(String(number))]))
            case .array(let array): return walk(array, path: path, depth: depth)
            case .object(let object): return walk(object, path: path, depth: depth)
            }
        }
        if let string = value as? String { return leaf(.string(text(string))) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return leaf(.bool(number.boolValue)) }
            let double = number.doubleValue
            let integral = !["f", "d"].contains(String(cString: number.objCType))
            if number is NSDecimalNumber || !double.isFinite || (integral && abs(double) > 9_007_199_254_740_991) {
                return leaf(.object(["$type": .string(number is NSDecimalNumber ? "decimal" : "number"), "value": .string(text(number.stringValue))]))
            }
            return leaf(.number(double))
        }
        if let date = value as? Date {
            guard date.timeIntervalSince1970.isFinite, abs(date.timeIntervalSince1970) <= 8_640_000_000_000 else { return marker("invalid-date") }
            return leaf(.object(["$type": .string("date"), "value": .string(ISO8601DateFormatter().string(from: date))]))
        }
        if let data = value as? NSData { return leaf(.object(["$type": .string("bytes"), "byteLength": .number(Double(data.length))])) }
        let name = String(reflecting: Swift.type(of: value))
        if let error = value as? Error {
            let ns = error as NSError
            let id = ObjectIdentifier(ns)
            if let previous = seen[id] { return leaf(.object(["$ref": .string(previous.path)])) }
            seen[id] = (path, ns)
            var result: [String: JSONValue] = ["$type": .string("error")]
            for (key, entry) in [("name", name as Any), ("message", ns.localizedDescription), ("domain", ns.domain), ("code", ns.code), ("userInfo", ns.userInfo)] {
                if full { truncated = true; break }
                result[key] = walk(entry, path: "\(path)/\(key)", depth: depth + 1)
            }
            return .object(result)
        }
        // Avoid Foundation's recursive bridging of self-referential ObjC collections.
        if !name.hasPrefix("Swift."), value is NSArray || value is NSDictionary || value is NSSet {
            return leaf(.object(["$type": .string(text(name, limit: 128))]))
        }
        if value is CustomReflectable && !name.hasPrefix("Swift.") { return leaf(.object(["$type": .string(text(name, limit: 128))])) }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .class {
            let id = ObjectIdentifier(value as AnyObject)
            if let previous = seen[id] { return leaf(.object(["$ref": .string(previous.path)])) }
            seen[id] = (path, value as AnyObject)
        }
        if mirror.displayStyle == .optional { return walk(mirror.children.first?.value, path: path, depth: depth + 1) }
        if mirror.displayStyle == .dictionary {
            let entries = Array(mirror.children.prefix(51)).map { child -> [Any] in
                let pair = Array(Mirror(reflecting: child.value).children.prefix(2))
                guard pair.count == 2 else { return [] }
                return [(pair[0].value as? AnyHashable)?.base ?? pair[0].value, pair[1].value]
            }
            if entries.count > 50 { truncated = true }
            if entries.prefix(50).contains(where: { !($0.first is String) }) {
                var values: [JSONValue] = []
                for pair in entries.prefix(50) where pair.count == 2 {
                    if full { truncated = true; values.append(marker("truncated")); break }
                    let key = pair[0]
                    let next = "\(path)/values/\(values.count)"
                    values.append(.array([walk(key, path: next + "/0", depth: depth + 1),
                        (key as? String).map(secret) == true ? marker("redacted") : walk(pair[1], path: next + "/1", depth: depth + 1)]))
                }
                return .object(["$type": .string("map"), "values": .array(values)])
            }
        }
        if mirror.displayStyle == .collection || mirror.displayStyle == .set {
            var result: [JSONValue] = []
            let itemsPath = mirror.displayStyle == .set ? path + "/values" : path
            for child in mirror.children {
                if result.count >= 50 || full { truncated = true; result.append(marker("truncated")); break }
                result.append(walk(child.value, path: "\(itemsPath)/\(result.count)", depth: depth + 1)); remaining -= 1
            }
            return mirror.displayStyle == .set ? .object(["$type": .string("set"), "values": .array(result)]) : .array(result)
        }
        var result: [String: JSONValue] = [:]
        if mirror.displayStyle != .dictionary { result["$type"] = .string(text(name, limit: 128)) }
        var count = 0
        for child in mirror.children {
            if count >= 50 || full { truncated = true; result["$truncated"] = .bool(true); break }
            let pair = mirror.displayStyle == .dictionary ? Array(Mirror(reflecting: child.value).children.prefix(2)) : []
            let rawKey = pair.first?.value
            let key = ((rawKey as? AnyHashable)?.base ?? rawKey) as? String ?? child.label ?? String(count)
            let entry = pair.count == 2 ? pair[1].value : child.value
            count += 1
            guard key.utf8.prefix(129).count <= 128 else { truncated = true; continue }
            remaining -= key.utf8.count + 3
            let next = path + "/" + key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
            result[key] = secret(key) ? marker("redacted") : walk(entry, path: next, depth: depth + 1)
        }
        return .object(result)
    }
}
