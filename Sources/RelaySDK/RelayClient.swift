import UIKit

/// A data-only sender. The application owns all UI and retry decisions.
@MainActor
public final class RelayClient {
    private let configuration: RelayConfiguration
    private let delivery: RelayDelivery
    private var context: [String: JSONValue]
    private var operations: [UUID: Task<RelayReceipt, Error>] = [:]
    private var destroyed = false
    private var replay: (any RelayReplayAttachment)?
    private struct SubmissionSnapshot {
        let context: [String: JSONValue]
        let invokedAt: String
        let metadata: JSONValue
    }

    public convenience init(configuration: RelayConfiguration, replay: (any RelayReplayProvider)? = nil) {
        self.init(configuration: configuration, session: RelayDelivery.makeSession(timeout: configuration.requestTimeout), replay: replay)
    }

    init(configuration: RelayConfiguration, session: URLSession, replay: (any RelayReplayProvider)? = nil) {
        self.context = configuration.context
        var configuration = configuration
        configuration.context = [:]
        self.configuration = configuration
        self.delivery = RelayDelivery(configuration: configuration, session: session)
        self.replay = replay?.attach(destination: RelayReplayDestination(configuration: configuration))
    }

    deinit { delivery.session.invalidateAndCancel() }

    public func setContext(_ context: [String: JSONValue]) throws {
        guard !destroyed else { throw RelaySendError(.destroyed, "This Relay client has been destroyed.") }
        try StrictJSON.validate(.object(context), code: .invalidOptions)
        self.context = context
    }

    public func clearContext() { context = [:] }

    public func send(data: JSONValue, from window: UIWindow? = nil,
                     options: RelaySendOptions = .init()) async throws -> RelayReceipt {
        try await send(data: data as Any, from: window, options: options)
    }

    public func send(data: Any?, from window: UIWindow? = nil,
                     options: RelaySendOptions = .init()) async throws -> RelayReceipt {
        guard !destroyed else {
            throw RelaySendError(.destroyed, "This Relay client has been destroyed.",
                                 submissionID: options.submissionID ?? UUID().uuidString.lowercased())
        }
        let snapshot = snapshot(window: window, options: options)
        return try await begin(input: data ?? NSNull(), window: window, options: options, snapshot: snapshot)
    }

    public func destroy() {
        destroyed = true; context = [:]
        for task in operations.values { task.cancel() }
        operations.removeAll(); delivery.session.invalidateAndCancel()
        replay?.detach(); replay = nil
    }

    private func snapshot(window: UIWindow?, options: RelaySendOptions) -> SubmissionSnapshot {
        let context = options.context ?? context
        let invokedAt = ISO8601DateFormatter().string(from: Date())
        let metadata = RelayNativeSupport.snapshot(window: window, appID: configuration.appID, appVersion: configuration.appVersion, appBuild: configuration.appBuild)
        return SubmissionSnapshot(context: context, invokedAt: invokedAt, metadata: metadata)
    }

    private func begin(input: Any, window: UIWindow?, options: RelaySendOptions,
                       snapshot: SubmissionSnapshot) async throws -> RelayReceipt {
        let submissionID = options.submissionID ?? UUID().uuidString.lowercased()
        var lease: (any RelayReplayLease)?
        do {
            guard !destroyed else { throw RelaySendError(.destroyed, "This Relay client has been destroyed.") }
            guard UUID(uuidString: submissionID) != nil else { throw RelaySendError(.invalidOptions, "submissionID must be a UUID. Reuse it only when retrying the same submission.") }
            try Task.checkCancellation()
            guard operations.count < 4 else { throw RelaySendError(.busy, "Four submissions are already active. Wait for one to finish.") }
            lease = replay?.freeze(submissionID: submissionID, isRetry: options.submissionID != nil,
                                   allowed: configuration.screenshotEnabled && options.screenshotEnabled != false, window: window)
            let form = input as? RelayFormData
            let data: JSONValue?
            let kind: String
            if let form { try form.validateStructure(); data = nil; kind = "data" }
            else if let value = try StrictJSON.value(input) { data = value; kind = "data" }
            else {
                let diagnostic = RelayDiagnostic.snapshot(input)
                data = .object(["type": .string(diagnostic.type), "value": diagnostic.value, "truncated": .bool(diagnostic.truncated)])
                kind = "diagnostic"
            }
            guard !destroyed else { throw RelaySendError(.destroyed, "This Relay client has been destroyed.") }
            try StrictJSON.validate(.object(snapshot.context), code: .invalidOptions)
            guard case .object(let metadata) = snapshot.metadata, let app = metadata["app"], let device = metadata["device"] else {
                throw RelaySendError(.delivery, "Could not collect app metadata.")
            }
            var envelope = RelayEnvelope(submissionId: submissionID, invokedAt: snapshot.invokedAt, kind: kind,
                                         data: data, app: app, device: device, context: snapshot.context)
            guard try JSONEncoder().encode(envelope).count <= 128 * 1024 else { throw RelaySendError(.invalidData, "Submission exceeds 128 KiB.") }
            let token = UUID()
            let hasReplay = replay != nil
            let task = Task<RelayReceipt, Error> { @MainActor [configuration, delivery, weak self] in
                try Task.checkCancellation()
                let form = try await form?.prepared(limits: configuration.uploadLimits)
                try Task.checkCancellation()
                if !hasReplay, configuration.screenshotEnabled, options.screenshotEnabled != false, let window {
                    // Capture is serialized on the main actor. The deadline includes any queued main-actor work.
                    let deadline = Date().addingTimeInterval(5)
                    await Task.yield()
                    try Task.checkCancellation()
                    envelope.screenshot = RelayNativeSupport.capture(window: window, deadline: deadline)
                }
                if let network = await Diagnostics.networkSnapshot(), case .object(var device) = envelope.device {
                    device.merge(network) { _, new in new }
                    envelope = RelayEnvelope(submissionId: envelope.submissionId, invokedAt: envelope.invokedAt, kind: envelope.kind,
                                             data: envelope.data, app: envelope.app, device: .object(device), context: envelope.context, screenshot: envelope.screenshot)
                }
                try Task.checkCancellation()
                let encoded = try JSONEncoder().encode(envelope)
                guard encoded.count <= 128 * 1024 else { throw RelaySendError(.invalidData, "Submission exceeds 128 KiB.") }
                if let onCollected = options.onCollected {
                    var collected = Data("{\"submission\":".utf8); collected.append(encoded)
                    if let form { collected.append(Data(",\"formData\":".utf8)); collected.append(try JSONEncoder().encode(form.collectedFields())) }
                    collected.append(125)
                    try? onCollected(String(decoding: collected, as: UTF8.self), envelope.screenshot?.data)
                }
                try Task.checkCancellation()
                guard self?.destroyed == false else { throw RelaySendError(.destroyed, "This Relay client has been destroyed.") }
                return try await delivery.submit(envelope, form: form, encodedEnvelope: encoded)
            }
            operations[token] = task
            defer { operations.removeValue(forKey: token) }
            let receipt = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
            try Task.checkCancellation()
            lease?.accepted()
            return receipt
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                lease?.cancel()
                throw RelaySendError(.cancelled, "Submission cancelled. It may already have reached the server; retry with the same submissionID.", submissionID: submissionID)
            }
            if let error = error as? RelaySendError { throw RelaySendError(error.code, error.message, submissionID: submissionID) }
            throw RelaySendError(.delivery, "Could not deliver the submission. Retry with the same submissionID.", submissionID: submissionID)
        }
    }
}
