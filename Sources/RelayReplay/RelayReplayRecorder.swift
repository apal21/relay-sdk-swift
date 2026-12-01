import UIKit
import RelaySDK

/// Opt-in, app-window video replay. Keep one recorder for clients in the same backend/team/app.
@MainActor public final class RelayReplayRecorder: RelayReplayProvider {
    private let native: RelayVideoRecorder
    private var attachments: [UUID: WeakReplayAttachment] = [:]
    private var queued: [ReplayJob] = []
    private var active: (id: UUID, attachment: UUID?, task: Task<Void, Never>)?
    private var scheduled = Set<UUID>()
    private var previewLease: UUID?
    private var destroyed = false
    private var ownershipObserver: NSObjectProtocol?

    public init(fps: Int? = nil) {
        native = RelayVideoRecorder(fps: fps)
        ownershipObserver = NotificationCenter.default.addObserver(forName: RelayVideoRecorder.ownershipAvailable, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.retryAttachments() }
        }
    }
    deinit { if let ownershipObserver { NotificationCenter.default.removeObserver(ownershipObserver) } }
    private func retryAttachments() { if !destroyed { for attachment in attachments.values { attachment.value?.ensureAttached() } } }
    public func setWindow(_ window: UIWindow?) { native.setWindow(window) }
    /// Selected local sampling rate, not measured capture or encoding throughput.
    public var currentFPS: Int? { native.currentFPS }

    public func attach(destination: RelayReplayDestination) -> (any RelayReplayAttachment)? {
        let attachment = ReplayAttachment(owner: self, destination: destination,
            nativeID: native.attach(scope: destination.scope, enabled: destination.configuration.screenshotEnabled))
        attachments[attachment.id] = WeakReplayAttachment(attachment)
        return attachment
    }

    /// Freezes and prepares local history without sending an event or making an HTTP request.
    public func preview(from window: UIWindow? = nil) async throws -> RelayReplayPreview {
        try Task.checkCancellation()
        guard !destroyed else { return RelayReplayPreview(omitted: "recorder-unavailable") }
        if let id = previewLease, native.deadline(leaseID: id) == nil { cancelPreview(id) }
        guard previewLease == nil, queued.count + (active == nil ? 0 : 1) < 4 else { return RelayReplayPreview(omitted: "replay-busy") }
        retryAttachments()
        let id = native.preview(window: window)
        guard native.deadline(leaseID: id) != nil else { return RelayReplayPreview(omitted: "replay-busy") }
        previewLease = id; scheduled.insert(id)
        do {
            let video = try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { continuation in
                    queued.append(ReplayJob(id: id, attachment: nil, work: .preview(continuation))); pump()
                }
            }, onCancel: { [weak self] in Task { @MainActor in self?.cancelPreview(id) } })
            try Task.checkCancellation()
            guard !destroyed, previewLease == id else { throw CancellationError() }
            return RelayReplayPreview(video: video, owner: self, leaseID: id)
        } catch { releasePreview(id); throw error }
    }

    public func clear() {
        active?.task.cancel()
        for job in queued { discard(job) }; queued.removeAll()
        if let id = previewLease { releasePreview(id) }
        scheduled = Set(active.map { [$0.id] } ?? []); native.clear()
    }

    public func destroy() {
        guard !destroyed else { return }
        destroyed = true
        if let ownershipObserver { NotificationCenter.default.removeObserver(ownershipObserver); self.ownershipObserver = nil }
        clear(); native.destroy()
    }

    fileprivate func freeze(attachment: ReplayAttachment, submissionID: String, isRetry: Bool, allowed: Bool, window: UIWindow?) -> any RelayReplayLease {
        attachment.ensureAttached()
        if attachment.nativeID != nil, attachment.destination.configuration.screenshotEnabled, allowed, let window { native.setWindow(window) }
        let id = native.freeze(attachmentID: attachment.nativeID ?? UUID(), submissionID: submissionID, isRetry: isRetry, allowed: allowed)
        return ReplayLease(owner: self, attachment: attachment.id, nativeID: id, submissionID: submissionID, destination: attachment.destination)
    }

    fileprivate func bind(_ attachment: ReplayAttachment) -> UUID? {
        native.attach(scope: attachment.destination.scope, enabled: attachment.destination.configuration.screenshotEnabled)
    }

    fileprivate func detach(id: UUID, nativeID: UUID?) {
        attachments.removeValue(forKey: id)
        queued.removeAll { job in if job.attachment == id { discard(job); return true }; return false }
        if active?.attachment == id { active?.task.cancel() }
        if let nativeID { native.detach(attachmentID: nativeID) }
    }

    fileprivate func cancel(leaseID: UUID) { native.release(leaseID: leaseID) }
    fileprivate func releasePreview(_ id: UUID) {
        if previewLease == id { previewLease = nil }
        native.release(leaseID: id)
    }

    private func cancelPreview(_ id: UUID) {
        guard previewLease == id else { return }
        if let index = queued.firstIndex(where: { $0.id == id }) { discard(queued.remove(at: index)) }
        if active?.id == id { active?.task.cancel() }
        releasePreview(id)
    }

    private func discard(_ job: ReplayJob) {
        if case .preview(let continuation) = job.work { continuation.resume(throwing: CancellationError()) }
        scheduled.remove(job.id); native.release(leaseID: job.id)
    }

    fileprivate func enqueue(_ lease: ReplayLease) {
        guard !destroyed, scheduled.insert(lease.nativeID).inserted else { return }
        guard queued.count + (active == nil ? 0 : 1) < 4 else { scheduled.remove(lease.nativeID); native.release(leaseID: lease.nativeID); return }
        queued.append(ReplayJob(id: lease.nativeID, attachment: lease.attachment, work: .event(lease.submissionID, lease.destination)))
        pump()
    }

    private func pump() {
        guard !destroyed, active == nil, !queued.isEmpty else { return }
        let job = queued.removeFirst()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = min(self.native.deadline(leaseID: job.id) ?? .distantPast, Date().addingTimeInterval(30))
            let remaining = min(30, max(0, deadline.timeIntervalSinceNow))
            let timer = Task { try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)); if !Task.isCancelled, self.active?.id == job.id { self.active?.task.cancel() } }
            var succeeded = false
            defer {
                timer.cancel(); if succeeded { self.native.release(leaseID: job.id) }; self.scheduled.remove(job.id)
                if self.active?.id == job.id { self.active = nil; self.pump() }
            }
            do {
                guard remaining > 0 else { throw CancellationError() }
                let video: RelayRecordedVideo
                do { video = try await self.native.materialize(leaseID: job.id) }
                catch is CancellationError { throw CancellationError() }
                catch { video = RelayRecordedVideo(url: nil, omitted: "encoding-failed", width: 0, height: 0, byteSize: 0, durationMs: 0, startedBeforeEventMs: 0, endedBeforeEventMs: 0) }
                try Task.checkCancellation()
                switch job.work {
                case .event(let submissionID, let destination):
                    try await ReplayUpload.send(video: video, submissionID: submissionID, destination: destination, deadline: deadline)
                    succeeded = true
                case .preview(let continuation): continuation.resume(returning: video)
                }
            } catch {
                if case .preview(let continuation) = job.work { continuation.resume(throwing: error) }
                // Event acceptance is final. Media failures never change its receipt.
            }
        }
        active = (job.id, job.attachment, task)
    }
}

/// Borrowed local media. Copy its URL before releasing it for longer-lived playback.
@MainActor public final class RelayReplayPreview {
    public let url: URL?
    public let omitted: String?
    public let width: Int
    public let height: Int
    public let durationMs: Int
    public let byteSize: Int
    private var owner: RelayReplayRecorder?
    private var leaseID: UUID?
    fileprivate init(video: RelayRecordedVideo, owner: RelayReplayRecorder, leaseID: UUID) {
        url = video.url; omitted = video.omitted; width = video.width; height = video.height; durationMs = video.durationMs; byteSize = video.byteSize
        self.owner = owner; self.leaseID = leaseID
    }
    fileprivate init(omitted: String) { url = nil; self.omitted = omitted; width = 0; height = 0; durationMs = 0; byteSize = 0 }
    public func release() { if let leaseID { owner?.releasePreview(leaseID); self.leaseID = nil; owner = nil } }
    deinit {
        let owner = owner, leaseID = leaseID
        if let leaseID { Task { @MainActor in owner?.releasePreview(leaseID) } }
    }
}

private struct ReplayJob {
    enum Work { case event(String, RelayReplayDestination), preview(CheckedContinuation<RelayRecordedVideo, Error>) }
    let id: UUID
    let attachment: UUID?
    let work: Work
}
private final class WeakReplayAttachment {
    weak var value: ReplayAttachment?
    init(_ value: ReplayAttachment) { self.value = value }
}

@MainActor private final class ReplayAttachment: RelayReplayAttachment {
    let id = UUID()
    let owner: RelayReplayRecorder
    let destination: RelayReplayDestination
    var nativeID: UUID?
    private var detached = false
    init(owner: RelayReplayRecorder, destination: RelayReplayDestination, nativeID: UUID?) {
        self.owner = owner; self.destination = destination; self.nativeID = nativeID
    }
    deinit {
        let owner = owner, id = id, nativeID = nativeID
        Task { @MainActor in owner.detach(id: id, nativeID: nativeID) }
    }
    func ensureAttached() { if !detached, nativeID == nil { nativeID = owner.bind(self) } }
    func freeze(submissionID: String, isRetry: Bool, allowed: Bool, window: UIWindow?) -> any RelayReplayLease {
        owner.freeze(attachment: self, submissionID: submissionID, isRetry: isRetry, allowed: allowed && !detached, window: window)
    }
    func detach() { guard !detached else { return }; detached = true; owner.detach(id: id, nativeID: nativeID) }
}

@MainActor private final class ReplayLease: RelayReplayLease {
    weak var owner: RelayReplayRecorder?
    let attachment: UUID
    let nativeID: UUID
    let submissionID: String
    let destination: RelayReplayDestination
    private var cancelled = false
    init(owner: RelayReplayRecorder, attachment: UUID, nativeID: UUID, submissionID: String, destination: RelayReplayDestination) {
        self.owner = owner; self.attachment = attachment; self.nativeID = nativeID; self.submissionID = submissionID; self.destination = destination
    }
    func accepted() { if !cancelled { owner?.enqueue(self) } }
    func cancel() { cancelled = true; owner?.cancel(leaseID: nativeID) }
}
