import Foundation

package struct RelayDelivery: Sendable {
    let configuration: RelayConfiguration
    let session: URLSession
    package init(configuration: RelayConfiguration, session: URLSession) { self.configuration = configuration; self.session = session }

    package static func makeSession(timeout: TimeInterval) -> URLSession {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = timeout; settings.timeoutIntervalForResource = timeout
        settings.httpCookieStorage = nil; settings.httpShouldSetCookies = false
        settings.urlCredentialStorage = nil; settings.urlCache = nil
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: settings, delegate: NoRelayRedirects(), delegateQueue: nil)
    }

    func submit(_ envelope: RelayEnvelope, form: RelayFormData? = nil, encodedEnvelope: Data? = nil) async throws -> RelayReceipt {
        try Task.checkCancellation()
        guard var metadata = try JSONSerialization.jsonObject(with: encodedEnvelope ?? JSONEncoder().encode(envelope)) as? [String: Any] else {
            throw RelaySendError(.invalidData, "Could not encode submission metadata.")
        }
        if let screenshot = envelope.screenshot {
            guard screenshot.byteSize <= 8 * 1024 * 1024 else { throw RelaySendError(.screenshotTooLarge, "Screenshot exceeds 8 MiB. Retry with screenshotEnabled: false.") }
            let body = try JSONSerialization.data(withJSONObject: ["submissionId": envelope.submissionId,
                "screenshot": ["mimeType": screenshot.mimeType, "width": screenshot.width, "height": screenshot.height, "byteSize": screenshot.byteSize]])
            let ticket: UploadTicket = try decode(try await send(apiRequest(action: "uploads", body: body)))
            if let receipt = ticket.receipt { return try validateReceipt(receipt, submissionID: envelope.submissionId) }
            guard let id = ticket.uploadId, !id.isEmpty, let url = ticket.url,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
                  url.user == nil, url.password == nil, url.fragment == nil, let fields = ticket.fields,
                  let expiry = ticket.expiresAt, date(expiry) != nil else {
                throw RelaySendError(.delivery, "Invalid screenshot upload ticket.")
            }
            try Task.checkCancellation()
            let boundary = "RelaySDK-\(UUID().uuidString)"
            var upload = URLRequest(url: url, timeoutInterval: configuration.requestTimeout)
            upload.httpMethod = "POST"
            upload.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            upload.httpBody = try multipartBody(fields: fields, screenshot: screenshot, boundary: boundary)
            _ = try await send(upload, screenshotUpload: true)
            metadata["uploadId"] = id
        }
        try Task.checkCancellation()
        let body = try JSONSerialization.data(withJSONObject: metadata)
        guard body.count <= 128 * 1024 else { throw RelaySendError(.invalidData, "Submission exceeds 128 KiB.") }
        var request = try apiRequest(body: body)
        if let form {
            let boundary = "RelaySDK-\(UUID().uuidString)"
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.httpBody = try form.encoded(metadata: body, boundary: boundary)
        }
        let response: ReceiptResponse = try decode(try await send(request))
        return try validateReceipt(response.receipt, submissionID: envelope.submissionId)
    }

    package func apiRequest(action: String = "", body: Data) throws -> URLRequest {
        var request = URLRequest(url: try configuration.endpoint(action: action), timeoutInterval: configuration.requestTimeout)
        request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.publishableKey, forHTTPHeaderField: "X-Relay-Key"); request.httpBody = body
        return request
    }

    package func send(_ request: URLRequest, screenshotUpload: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw RelaySendError(.delivery, "Invalid HTTP response.") }
        guard (200..<300).contains(response.statusCode) else {
            if screenshotUpload && response.statusCode == 413 { throw RelaySendError(.screenshotTooLarge, "Screenshot exceeds the server limit. Retry with screenshotEnabled: false.") }
            throw RelaySendError(.delivery, "Relay request failed (HTTP \(response.statusCode)).")
        }
        guard response.expectedContentLength <= 64 * 1024 else { throw RelaySendError(.delivery, "Relay response exceeds 64 KiB.") }
        return try await withTaskCancellationHandler(operation: {
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < 64 * 1024 else { throw RelaySendError(.delivery, "Relay response exceeds 64 KiB.") }
                data.append(byte)
            }
            try Task.checkCancellation()
            return data
        }, onCancel: { bytes.task.cancel() })
    }

    private func decode<Value: Decodable>(_ data: Data) throws -> Value {
        do { return try JSONDecoder().decode(Value.self, from: data) }
        catch { throw RelaySendError(.delivery, "Invalid relay response.") }
    }

    private func validateReceipt(_ receipt: RelayReceipt?, submissionID: String) throws -> RelayReceipt {
        guard let receipt, receipt.submissionID == submissionID, !receipt.id.isEmpty,
              date(receipt.receivedAt) != nil else { throw RelaySendError(.delivery, "Invalid submission receipt.") }
        return receipt
    }

    private func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let result = formatter.date(from: text) { return result }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    private func multipartBody(fields: [String: String], screenshot: RelayScreenshot, boundary: String) throws -> Data {
        var body = Data()
        for name in fields.keys.sorted() {
            let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\"\\"))
            guard !name.isEmpty, name != "file", name.rangeOfCharacter(from: invalid) == nil else { throw RelaySendError(.delivery, "Invalid upload field.") }
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(fields[name]!)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"relay.png\"\r\nContent-Type: image/png\r\n\r\n".utf8))
        body.append(screenshot.data); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }
}

private struct ReceiptResponse: Decodable { let receipt: RelayReceipt }
private struct UploadTicket: Decodable {
    let uploadId: String?
    let url: URL?
    let fields: [String: String]?
    let expiresAt: String?
    let receipt: RelayReceipt?
}

private final class NoRelayRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
