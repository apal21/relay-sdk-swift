import Foundation
import RelaySDK

/// The optional target owns every replay HTTP call; RelaySDK only knows the provider hooks.
enum ReplayUpload {
    static func send(video: RelayRecordedVideo, submissionID: String, destination: RelayReplayDestination, deadline: Date) async throws {
        func checkDeadline() throws {
            try Task.checkCancellation()
            guard Date() < deadline else { throw CancellationError() }
        }
        try checkDeadline()
        let configuration = destination.configuration
        let session = RelayDelivery.makeSession(timeout: max(0.001, min(30, configuration.requestTimeout, deadline.timeIntervalSinceNow)))
        defer { session.invalidateAndCancel() }
        let delivery = RelayDelivery(configuration: configuration, session: session)
        func send(_ request: URLRequest) async throws -> Data {
            try checkDeadline()
            var request = request; request.timeoutInterval = max(0.001, min(30, configuration.requestTimeout, deadline.timeIntervalSinceNow))
            let result = try await delivery.send(request)
            try checkDeadline()
            return result
        }
        var body: [String: Any] = ["protocolVersion": 1, "submissionId": submissionID]
        if video.url != nil {
            body["video"] = ["mimeType": "video/mp4", "byteSize": video.byteSize, "width": video.width, "height": video.height,
                             "durationMs": video.durationMs, "startedBeforeEventMs": video.startedBeforeEventMs, "endedBeforeEventMs": video.endedBeforeEventMs]
        } else { body["omitted"] = video.omitted ?? "history-unavailable" }
        let ticket = try JSONDecoder().decode(ReplayResponse.self, from: await send(delivery.apiRequest(action: "replays", body: JSONSerialization.data(withJSONObject: body))))
        guard !ticket.id.isEmpty, ["pending", "ready", "omitted", "failed", "expired"].contains(ticket.status) else { throw ReplayUploadError.invalidResponse }
        guard ticket.status == "pending" else { return }
        guard let file = video.url, let upload = ticket.upload, ["http", "https"].contains(upload.url.scheme?.lowercased() ?? ""), upload.url.host?.isEmpty == false,
              upload.url.user == nil, upload.url.password == nil, upload.url.fragment == nil else { throw ReplayUploadError.invalidResponse }
        try Task.checkCancellation()
        let boundary = "RelayReplay-\(UUID().uuidString)"
        // The native recorder caps the MP4 at 2 MiB; caller files never enter this path.
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        guard bytes.count == video.byteSize, bytes.count <= 2 * 1024 * 1024 else { throw ReplayUploadError.invalidResponse }
        var multipart = Data()
        for name in upload.fields.keys.sorted() {
            guard !name.isEmpty, name != "file", name.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "\"\\"))) == nil else { throw ReplayUploadError.invalidResponse }
            multipart.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(upload.fields[name]!)\r\n".utf8))
        }
        multipart.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"relay.mp4\"\r\nContent-Type: video/mp4\r\n\r\n".utf8))
        multipart.append(bytes); multipart.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: upload.url, timeoutInterval: min(30, configuration.requestTimeout))
        request.httpMethod = "POST"; request.httpBody = multipart
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        _ = try await send(request)
        try Task.checkCancellation()
        guard let id = ticket.id.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")), ticket.id != ".", ticket.id != ".." else { throw ReplayUploadError.invalidResponse }
        let response = try JSONDecoder().decode(ReplayResponse.self, from: await send(delivery.apiRequest(action: "replays/\(id)/complete", body: Data("{}".utf8))))
        guard response.id == ticket.id, response.status == "ready" else { throw ReplayUploadError.invalidResponse }
    }
}
private enum ReplayUploadError: Error { case invalidResponse }
private struct ReplayResponse: Decodable {
    let id: String
    let status: String
    let upload: Upload?
    struct Upload: Decodable { let url: URL; let fields: [String: String] }
}
