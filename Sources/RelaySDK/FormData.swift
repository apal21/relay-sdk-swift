import Foundation

/// Explicit multipart fields and files. Append order and repeated names are preserved.
public struct RelayFormData: Sendable {
    enum Content: Sendable { case text(String), data(Data, String, String), file(URL, String?, String) }
    struct Part: Sendable { let name: String; let content: Content }
    var parts: [Part] = []
    public init() {}
    public mutating func append(_ name: String, value: String) { parts.append(Part(name: name, content: .text(value))) }
    public mutating func append(_ name: String, data: Data, filename: String, mimeType: String = "application/octet-stream") {
        parts.append(Part(name: name, content: .data(data, filename, mimeType)))
    }
    public mutating func append(_ name: String, file: URL, filename: String? = nil, mimeType: String = "application/octet-stream") {
        parts.append(Part(name: name, content: .file(file, filename, mimeType)))
    }

    func validateStructure() throws {
        guard parts.count <= 1000 else { throw RelaySendError(.invalidData, "Multipart data exceeds 1,000 parts.") }
        var textBytes = 0
        func header(_ text: String, limit: Int, name: Bool = false) throws {
            guard !text.isEmpty, text.utf8.prefix(limit + 1).count <= limit, !text.utf8.contains(where: { $0 == 13 || $0 == 10 || $0 == 0 }),
                  !name || !text.hasPrefix("_relay_") else { throw RelaySendError(.invalidData, "Invalid or oversized multipart field name/header.") }
        }
        for part in parts {
            try header(part.name, limit: 128, name: true); textBytes += part.name.utf8.count
            switch part.content {
            case .text(let text): textBytes += text.utf8.prefix(64 * 1024 + 1).count
            case .data(_, let filename, let mimeType): try header(filename, limit: 255); try header(mimeType, limit: 127)
            case .file(let url, let name, let mimeType):
                try header(name ?? url.lastPathComponent, limit: 255); try header(mimeType, limit: 127)
                guard url.isFileURL else { throw RelaySendError(.invalidData, "Use a readable local file URL.") }
            }
            guard textBytes <= 64 * 1024 else { throw RelaySendError(.invalidData, "Multipart text and names exceed 64 KiB.") }
        }
    }

    func prepared(limits: RelayUploadLimits) async throws -> RelayFormData {
        try Task.checkCancellation()
        let task = Task.detached { () throws -> RelayFormData in
            try validateStructure()
            let count = parts.reduce(0) { value, part in if case .text = part.content { return value }; return value + 1 }
            guard count > 0 else { return self }
            guard limits.maxFiles > 0, limits.maxFileBytes > 0, limits.maxTotalFileBytes > 0, count <= limits.maxFiles else {
                throw RelaySendError(.invalidData, "Files are disabled or exceed the configured file count limit.")
            }
            var sizes: [Int] = []; var total = 0
            // Approve every known size before reading any file contents.
            for part in parts {
                try Task.checkCancellation()
                let size: Int
                switch part.content {
                case .text: size = 0
                case .data(let data, _, _): size = data.count
                case .file(let url, _, _):
                    do {
                        var source = url
                        source.removeAllCachedResourceValues()
                        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard values.isRegularFile == true, let bytes = values.fileSize else { throw RelaySendError(.invalidData, "Expected a readable regular file.") }
                        size = bytes
                    } catch { throw RelaySendError(.invalidData, "Could not inspect a multipart file. Keep it unchanged and readable until send finishes.") }
                }
                let sum = total.addingReportingOverflow(size)
                guard size >= 0, size <= limits.maxFileBytes, !sum.overflow, sum.partialValue <= limits.maxTotalFileBytes else {
                    throw RelaySendError(.invalidData, "Multipart files exceed the configured per-file or combined byte limit.")
                }
                total = sum.partialValue; sizes.append(size)
            }
            var result = RelayFormData()
            for (index, part) in parts.enumerated() {
                try Task.checkCancellation()
                if case .file(let url, let name, let mimeType) = part.content {
                    let data: Data
                    do {
                        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
                        guard sizes[index] < Int.max else { throw RelaySendError(.invalidData, "File size cannot be represented safely.") }
                        data = try handle.read(upToCount: sizes[index] + 1) ?? Data()
                    } catch { throw RelaySendError(.invalidData, "Could not read a multipart file. Keep it unchanged and readable until send finishes.") }
                    guard data.count == sizes[index] else { throw RelaySendError(.invalidData, "A multipart file changed while being read. Retry with unchanged files.") }
                    result.append(part.name, data: data, filename: name ?? url.lastPathComponent, mimeType: mimeType)
                } else { result.parts.append(part) }
            }
            return result
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    func collectedFields() throws -> JSONValue {
        .array(try parts.map { part in
            var field: [String: JSONValue] = ["name": .string(part.name)]
            switch part.content {
            case .text(let value): field["value"] = .string(value)
            case .data(let data, let name, let mimeType): field["file"] = .object(["name": .string(name), "mimeType": .string(mimeType), "byteSize": .number(Double(data.count))])
            case .file: throw RelaySendError(.invalidData, "Multipart file was not prepared.")
            }
            return .object(field)
        })
    }

    func encoded(metadata: Data, boundary: String) throws -> Data {
        var result = Data()
        func append(_ data: Data) throws {
            guard !result.count.addingReportingOverflow(data.count).overflow else { throw RelaySendError(.invalidData, "Multipart body size cannot be represented safely.") }
            result.append(data)
        }
        func quoted(_ value: String) -> String { value.replacingOccurrences(of: "\"", with: "%22") }
        func start(_ name: String, filename: String? = nil, mimeType: String? = nil) throws {
            var header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(quoted(name))\""
            if let filename { header += "; filename=\"\(quoted(filename))\"" }
            header += "\r\n"; if let mimeType { header += "Content-Type: \(mimeType)\r\n" }; header += "\r\n"
            try append(Data(header.utf8))
        }
        for part in parts {
            try Task.checkCancellation()
            switch part.content {
            case .text(let value): try start(part.name); try append(Data(value.utf8))
            case .data(let value, let filename, let mime): try start(part.name, filename: filename, mimeType: mime); try append(value)
            case .file: throw RelaySendError(.invalidData, "Multipart file was not prepared.")
            }
            try append(Data("\r\n".utf8))
        }
        try start("_relay_metadata"); try append(metadata); try append(Data("\r\n--\(boundary)--\r\n".utf8))
        return result
    }
}
