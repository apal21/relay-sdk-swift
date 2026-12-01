import Foundation
import CoreFoundation

public struct RelaySendOptions: Sendable {
    public var submissionID: String?
    public var context: [String: JSONValue]?
    public var screenshotEnabled: Bool?
    public var onCollected: (@MainActor @Sendable (String, Data?) throws -> Void)?

    public init(submissionID: String? = nil, context: [String: JSONValue]? = nil, screenshotEnabled: Bool? = nil,
                onCollected: (@MainActor @Sendable (String, Data?) throws -> Void)? = nil) {
        self.submissionID = submissionID; self.context = context; self.screenshotEnabled = screenshotEnabled; self.onCollected = onCollected
    }
}

public struct RelayReceipt: Codable, Equatable, Sendable {
    public let id: String
    public let submissionID: String
    public let receivedAt: String
    enum CodingKeys: String, CodingKey { case id, receivedAt; case submissionID = "submissionId" }
}

public struct RelaySendError: Error, LocalizedError, Sendable {
    public enum Code: String, Sendable {
        case invalidData = "invalid-data", invalidOptions = "invalid-options", configuration
        case busy, cancelled, destroyed, delivery, screenshotTooLarge = "screenshot-too-large"
    }
    public let code: Code
    public let submissionID: String?
    public let message: String
    public var errorDescription: String? { message }
    init(_ code: Code, _ message: String, submissionID: String? = nil) {
        self.code = code; self.message = message; self.submissionID = submissionID
    }
}

struct RelayEnvelope: Encodable, Sendable {
    let schemaVersion = 2
    let submissionId: String
    let invokedAt: String
    let kind: String
    let data: JSONValue?
    let app: JSONValue
    let sdk: JSONValue = .object(["name": .string("relay-ios"), "version": .string("0.1.1"), "platform": .string("ios")])
    let device: JSONValue
    let context: [String: JSONValue]
    var screenshot: RelayScreenshot?

    enum CodingKeys: String, CodingKey { case schemaVersion, submissionId, invokedAt, kind, data, app, sdk, device, context, screenshot }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion); try values.encode(submissionId, forKey: .submissionId)
        try values.encode(invokedAt, forKey: .invokedAt); try values.encode(kind, forKey: .kind)
        try values.encodeIfPresent(data, forKey: .data); try values.encode(app, forKey: .app); try values.encode(sdk, forKey: .sdk)
        try values.encode(device, forKey: .device); try values.encode(context, forKey: .context)
        if let screenshot {
            try values.encode(["mimeType": JSONValue.string(screenshot.mimeType), "width": .number(Double(screenshot.width)),
                               "height": .number(Double(screenshot.height)), "byteSize": .number(Double(screenshot.data.count))], forKey: .screenshot)
        }
    }
}

enum StrictJSON {
    /// Nil means the value needs bounded diagnostic normalization, not JSON coercion.
    static func value(_ input: Any) throws -> JSONValue? {
        if let json = input as? JSONValue { try validate(json); return json }
        var active = Set<ObjectIdentifier>()
        var nodes = 0
        var bytes = 0
        func text(_ value: String) throws {
            bytes += value.utf8.prefix(64 * 1024 + 1).count
            guard bytes <= 64 * 1024 else { throw RelaySendError(.invalidData, "JSON exceeds 64 KiB.") }
        }
        func walk(_ input: Any, depth: Int) throws -> JSONValue? {
            nodes += 1
            guard depth <= 32, nodes <= 10_000 else { throw RelaySendError(.invalidData, "JSON exceeds 32 levels or 10,000 values.") }
            if let json = input as? JSONValue {
                try validate(json)
                let count = try JSONEncoder().encode(json).count; bytes += count
                guard bytes <= 64 * 1024 else { throw RelaySendError(.invalidData, "JSON exceeds 64 KiB.") }
                return json
            }
            if input is NSNull { return .null }
            if input is Error { return nil }
            if let value = input as? String { try text(value); return .string(value) }
            if let number = input as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
                let value = number.doubleValue
                guard value.isFinite, !(number is NSDecimalNumber) else { return nil }
                let integral = !["f", "d"].contains(String(cString: number.objCType))
                guard !integral || abs(value) <= 9_007_199_254_740_991 else { return nil }
                return .number(value)
            }
            if let array = input as? NSArray {
                let id = ObjectIdentifier(array)
                guard active.insert(id).inserted else { return nil }
                defer { active.remove(id) }
                guard array.count <= 10_000 - nodes else { throw RelaySendError(.invalidData, "JSON exceeds 10,000 values.") }
                var result: [JSONValue] = []
                for index in 0..<array.count { guard let value = try walk(array.object(at: index), depth: depth + 1) else { return nil }; result.append(value) }
                return .array(result)
            }
            if let object = input as? NSDictionary {
                let id = ObjectIdentifier(object)
                guard active.insert(id).inserted else { return nil }
                defer { active.remove(id) }
                guard object.count <= 10_000 - nodes else { throw RelaySendError(.invalidData, "JSON exceeds 10,000 values.") }
                var result: [String: JSONValue] = [:]
                for (key, entry) in object {
                    guard let key = key as? String else { return nil }
                    try text(key)
                    guard let value = try walk(entry, depth: depth + 1) else { return nil }; result[key] = value
                }
                return .object(result)
            }
            return nil
        }
        guard let value = try walk(input, depth: 0) else { return nil }
        try validate(value)
        return value
    }

    static func validate(_ value: JSONValue, code: RelaySendError.Code = .invalidData) throws {
        var nodes = 0
        var remainingBytes = 64 * 1024
        func account(_ text: String) throws {
            // Bound the preflight scan before asking the encoder to allocate output.
            remainingBytes -= text.utf8.prefix(remainingBytes + 1).count
            guard remainingBytes >= 0 else { throw RelaySendError(code, "JSON exceeds 64 KiB.") }
        }
        func visit(_ value: JSONValue, depth: Int) throws {
            nodes += 1
            guard depth <= 32, nodes <= 10_000 else { throw RelaySendError(code, "JSON exceeds 32 levels or 10,000 values.") }
            switch value {
            case .string(let text): try account(text)
            case .number(let number):
                guard number.isFinite else { throw RelaySendError(code, "JSON numbers must be finite.") }
            case .array(let values): for value in values { try visit(value, depth: depth + 1) }
            case .object(let values): for (key, value) in values { try account(key); try visit(value, depth: depth + 1) }
            default: break
            }
        }
        try visit(value, depth: 0)
        guard try JSONEncoder().encode(value).count <= 64 * 1024 else { throw RelaySendError(code, "JSON exceeds 64 KiB.") }
    }

    static func validID(_ value: String) -> Bool {
        value != "." && value != ".." && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 128 && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
}
