import UIKit
import AVFoundation
import VideoToolbox
import Darwin

/// A frozen MP4 or a reason why no recording was available. The recorder owns the file.
struct RelayRecordedVideo: Sendable {
    let url: URL?
    let omitted: String?
    let width: Int
    let height: Int
    let byteSize: Int
    let durationMs: Int
    let startedBeforeEventMs: Int
    let endedBeforeEventMs: Int
}

/// Native recording only. This file also powers the React Native addon; it has no delivery dependency.
@MainActor final class RelayVideoRecorder {
    private let encoder = ReplayEncoder()
    private let fixedFPS: Int?
    private var fps: Int
    private weak var window: UIWindow?
    private var scope: String?
    private var attachments: [UUID: Bool] = [:]
    private static weak var activeRecorder: RelayVideoRecorder?
    static let ownershipAvailable = Notification.Name("app.feedbackrelay.replay.ownershipAvailable")
    private var leases: [UUID: FrozenReplay] = [:]
    private var exportReservations: [UUID: Int] = [:]
    private var timer: Timer?
    private var lastFrame = 0.0
    private var lastTick = 0.0
    private var schedulingLag = 0.0
    private var lastSample = 0.0
    private var lastCPU = 0.0
    private var healthySamples = 0
    private var captureCost = 0.0
    private var encoderCost = 0.0
    private var lastBattery = 0.0
    private var batteryLevel: Float = -1
    private var capturePending = false
    private var generation = UUID()
    private var leaseGeneration = UUID()
    private var destroyed = false
    private var backgroundObserver: NSObjectProtocol?

    init(fps: Int? = nil) {
        ReplayTemporaryFiles.pruneOnce()
        fixedFPS = fps.flatMap { (1...10).contains($0) ? $0 : nil }; self.fps = fixedFPS ?? 1
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resetEpoch() }
        }
    }

    deinit { timer?.invalidate(); if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }; encoder.stop() }

    func attach(scope: String, enabled: Bool = true) -> UUID? {
        guard !destroyed, self.scope == nil || self.scope == scope else { return nil }
        self.scope = scope
        guard !enabled || Self.activeRecorder == nil || Self.activeRecorder === self else { return nil }
        if enabled { Self.activeRecorder = self }
        let id = UUID(); attachments[id] = enabled; start(); return id
    }

    var currentFPS: Int? {
        guard !destroyed, Self.activeRecorder === self, attachments.values.contains(true),
              let window = window ?? Self.activeWindow(), !window.isHidden, window.windowScene?.activationState == .foregroundActive else { return nil }
        return fps
    }

    func setWindow(_ window: UIWindow?) {
        guard !destroyed else { return }
        if self.window !== window { resetEpoch(); self.window = window }
        start()
    }

    func preview(attachmentID: UUID? = nil, window: UIWindow? = nil) -> UUID {
        let id = attachmentID ?? attachments.first(where: { $0.value })?.key ?? attachments.keys.first ?? UUID()
        if attachments[id] == true, let window { setWindow(window) }
        return freeze(attachmentID: id, submissionID: UUID().uuidString, isRetry: false, allowed: attachments[id] == true)
    }

    func freeze(attachmentID: UUID, submissionID: String, isRetry: Bool, allowed: Bool) -> UUID {
        expire()
        if let existing = leases.first(where: { $0.value.attachmentID == attachmentID && $0.value.submissionID == submissionID }) {
            if !allowed || attachments[attachmentID] == false {
                if let file = existing.value.file { try? FileManager.default.removeItem(at: file) }
                leases[existing.key] = FrozenReplay(attachmentID: attachmentID, submissionID: submissionID,
                    frames: ReplayFrames(samples: [], width: 0, height: 0, eventTime: existing.value.frames.eventTime, bytes: 0),
                    omitted: "capture-disabled", expiresAt: existing.value.expiresAt, expiresDate: existing.value.expiresDate)
            }
            return existing.key
        }
        let id = UUID(); let now = CACurrentMediaTime()
        let reason: String?
        if destroyed { reason = "recorder-unavailable" }
        else if attachments[attachmentID] == nil { reason = Self.activeRecorder != nil && Self.activeRecorder !== self ? "replay-busy" : "recorder-unavailable" }
        else if !allowed || attachments[attachmentID] == false { reason = "capture-disabled" }
        else if isRetry { reason = "retry-history-unavailable" }
        else if leases.count >= 4 { reason = "replay-busy" }
        else { reason = nil }
        let snapshot = reason == nil ? encoder.snapshot(at: now) : ReplayFrames(samples: [], width: 0, height: 0, eventTime: now, bytes: 0)
        // Reserve the full rolling budget so later encoder output cannot exceed the shared cap.
        let retained = leases.values.reduce(2 * 1024 * 1024) { $0 + ($1.frames.bytes > 0 ? $1.frames.bytes * 3 + 64 * 1024 : 0) }
            + exportReservations.filter { (leases[$0.key]?.frames.bytes ?? 0) == 0 }.values.reduce(0, +)
        let omission = reason ?? (snapshot.samples.isEmpty ? "history-unavailable" : retained + snapshot.bytes * 3 + 64 * 1024 > 8 * 1024 * 1024 ? "replay-budget" : nil)
        // Omitted leases contain no image data and still register their reason after event acceptance.
        let lease = FrozenReplay(attachmentID: attachmentID, submissionID: submissionID,
                                 frames: omission == nil ? snapshot : ReplayFrames(samples: [], width: 0, height: 0, eventTime: now, bytes: 0),
                                 omitted: omission, expiresAt: now + 60, expiresDate: Date().addingTimeInterval(60))
        // Never evict a live frozen clip just to admit another. Omitted descriptors are cheap,
        // but cap them too; the adapter handles a missing lease as replay-busy.
        if leases.count < 4 { leases[id] = lease }
        return id
    }

    func deadline(leaseID: UUID, now: Date = Date()) -> Date? {
        guard let lease = leases[leaseID], now < lease.expiresDate, CACurrentMediaTime() < lease.expiresAt else { release(leaseID: leaseID); return nil }
        return lease.expiresDate
    }

    func materialize(leaseID: UUID) async throws -> RelayRecordedVideo {
        expire()
        guard let lease = leases[leaseID] else { return Self.omitted("replay-unavailable") }
        if let omitted = lease.omitted { return Self.omitted(omitted) }
        if let url = lease.file { return try Self.descriptor(url: url, frames: lease.frames) }
        guard exportReservations.isEmpty else { return Self.omitted("replay-busy") }
        exportReservations[leaseID] = lease.frames.bytes * 3 + 64 * 1024
        defer { exportReservations.removeValue(forKey: leaseID); releaseOwnershipIfIdle() }
        let generation = leaseGeneration
        let frames = lease.frames
        let deadline = min(lease.expiresAt, CACurrentMediaTime() + 30)
        let task = Task.detached(priority: .utility) { try ReplayEncoder.mux(frames, deadline: deadline, expiresAt: lease.expiresDate) }
        let url = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        guard !Task.isCancelled, self.leaseGeneration == generation, leases[leaseID] != nil, CACurrentMediaTime() < lease.expiresAt, Date() < lease.expiresDate else {
            try? FileManager.default.removeItem(at: url); throw CancellationError()
        }
        leases[leaseID]?.file = url
        return try Self.descriptor(url: url, frames: frames)
    }

    func release(leaseID: UUID) {
        if let lease = leases.removeValue(forKey: leaseID), let file = lease.file { try? FileManager.default.removeItem(at: file) }
    }

    func detach(attachmentID: UUID) {
        attachments.removeValue(forKey: attachmentID)
        for (id, lease) in leases where lease.attachmentID == attachmentID { release(leaseID: id) }
        if !attachments.values.contains(true) { timer?.invalidate(); timer = nil; resetEpoch(); releaseOwnershipIfIdle() }
        if attachments.isEmpty { clear(); scope = nil }
    }

    func clear() {
        leaseGeneration = UUID()
        resetEpoch()
        for id in Array(leases.keys) { release(leaseID: id) }
    }

    func destroy() {
        guard !destroyed else { return }
        destroyed = true; timer?.invalidate(); timer = nil; clear(); attachments.removeAll(); scope = nil; window = nil
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver); self.backgroundObserver = nil }
        encoder.stop()
        releaseOwnershipIfIdle()
    }

    private func releaseOwnershipIfIdle() {
        if !attachments.values.contains(true), exportReservations.isEmpty, Self.activeRecorder === self {
            Self.activeRecorder = nil
            NotificationCenter.default.post(name: Self.ownershipAvailable, object: nil)
        }
    }

    private func start() {
        guard !destroyed, attachments.values.contains(true), timer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        expire()
        guard !destroyed, attachments.values.contains(true), let window = window ?? Self.activeWindow(), !window.isHidden, window.windowScene?.activationState == .foregroundActive else { return }
        if self.window == nil { self.window = window }
        let now = CACurrentMediaTime()
        if lastTick > 0 { schedulingLag = max(schedulingLag, max(0, now - lastTick - 0.1)) }; lastTick = now
        if now - lastSample >= 2.5 { sample(now: now) }
        guard !capturePending, now - lastFrame >= 1 / Double(fps) else { return }
        lastFrame = now
        let bounds = window.bounds
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width > 0, bounds.height > 0 else { return }
        let ratio = min(1, 720 / max(bounds.width, bounds.height))
        let width = max(2, Int(bounds.width * ratio) / 2 * 2), height = max(2, Int(bounds.height * ratio) / 2 * 2)
        let size = CGSize(width: width, height: height)
        guard let scale = Self.captureScale(bounds: bounds, size: size) else { return }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        var rendered = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.scaleBy(x: scale.width, y: scale.height)
            rendered = window.drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        guard rendered, let cgImage = image.cgImage else { return }
        captureCost = CACurrentMediaTime() - now
        capturePending = true
        let generation = generation
        let encodedAt = CACurrentMediaTime()
        encoder.encode(image: cgImage, time: now, fps: fps) { [weak self] in
            Task { @MainActor in guard let self else { return }; self.capturePending = false; if self.generation == generation { self.encoderCost = CACurrentMediaTime() - encodedAt } }
        }
    }

    static func captureScale(bounds: CGRect, size: CGSize) -> CGSize? {
        let scale = CGSize(width: size.width / bounds.width, height: size.height / bounds.height)
        guard scale.width.isFinite, scale.height.isFinite, scale.width > 0, scale.height > 0 else { return nil }
        return scale
    }

    private func sample(now: Double) {
        guard fixedFPS == nil else { lastSample = now; return }
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        defer { lastCPU = cpu; lastSample = now; schedulingLag = 0 }
        let process = ProcessInfo.processInfo
        let busy = lastSample > 0 ? (cpu - lastCPU) / (now - lastSample) / Double(max(1, process.activeProcessorCount)) : 0
        if now - lastBattery >= 60 {
            let device = UIDevice.current, monitoring = UIDevice.current.isBatteryMonitoringEnabled
            if !monitoring { device.isBatteryMonitoringEnabled = true }
            batteryLevel = device.batteryLevel
            if !monitoring { device.isBatteryMonitoringEnabled = false }
            lastBattery = now
        }
        let constrained = process.isLowPowerModeEnabled || process.thermalState == .serious || process.thermalState == .critical || os_proc_available_memory() < 64 * 1024 * 1024 || (batteryLevel >= 0 && batteryLevel <= 0.2)
        var cap = min(5, max(1, Int(0.05 / max(0.000_001, captureCost))))
        if constrained || busy >= 0.5 || schedulingLag >= 0.1 { cap = 1 }
        else if busy >= 0.25 || schedulingLag >= 0.05 || encoderCost >= 0.2 { cap = min(cap, 2) }
        if fps > cap { fps = cap; healthySamples = 0 }
        else if fps < cap { healthySamples += 1; if healthySamples >= 3 { fps += 1; healthySamples = 0 } }
        else { healthySamples = 0 }
    }

    private func resetEpoch() {
        generation = UUID(); lastFrame = 0; lastTick = 0; healthySamples = 0
        encoder.clear()
    }

    private static func activeWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.flatMap(\.windows).filter { $0.isKeyWindow && !$0.isHidden }
        return windows.count == 1 ? windows[0] : nil
    }

    private func expire() {
        let now = CACurrentMediaTime()
        for (id, lease) in leases where now >= lease.expiresAt || Date() >= lease.expiresDate { release(leaseID: id) }
    }

    private static func omitted(_ reason: String) -> RelayRecordedVideo {
        RelayRecordedVideo(url: nil, omitted: reason, width: 0, height: 0, byteSize: 0, durationMs: 0, startedBeforeEventMs: 0, endedBeforeEventMs: 0)
    }

    private static func descriptor(url: URL, frames: ReplayFrames) throws -> RelayRecordedVideo {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 2 * 1024 * 1024, let first = frames.samples.first else { throw ReplayFailure.encoding }
        let start = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(first))
        let end = ReplayEncoder.endTime(frames)
        return RelayRecordedVideo(url: url, omitted: nil, width: frames.width, height: frames.height, byteSize: size,
                                  durationMs: max(1, Int((end - start) * 1000)), startedBeforeEventMs: max(0, Int((frames.eventTime - start) * 1000)), endedBeforeEventMs: max(0, Int((frames.eventTime - end) * 1000)))
    }
}

enum ReplayFailure: Error { case encoding, expired }
private struct FrozenReplay {
    let attachmentID: UUID
    let submissionID: String
    let frames: ReplayFrames
    let omitted: String?
    let expiresAt: Double
    let expiresDate: Date
    var file: URL?
}
struct ReplayFrames: @unchecked Sendable {
    let samples: [CMSampleBuffer]
    let width: Int
    let height: Int
    let eventTime: Double
    let bytes: Int
}

final class ReplayEncoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.feedbackrelay.replay.encoder", qos: .utility)
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var width = 0, height = 0
    private var samples: [CMSampleBuffer] = []
    private var bytes = 0
    private var lastKeyframe = 0.0
    private var stopped = false
    private var minimumTime = 0.0

    func encode(image: CGImage, time: Double, fps: Int, completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            defer { completion() }
            guard !stopped else { return }
            if session == nil || image.width != width || image.height != height {
                invalidate(); reset()
                width = image.width; height = image.height
                var created: VTCompressionSession?
                let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                    encoderSpecification: nil, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                    compressedDataAllocator: nil, outputCallback: { refcon, _, status, _, sample in
                        guard status == noErr, let sample, let refcon else { return }
                        Unmanaged<ReplayEncoder>.fromOpaque(refcon).takeUnretainedValue().append(sample)
                    }, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &created)
                guard status == noErr, let created else { return }
                session = created
                VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
                VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
                VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: 500_000 as CFNumber)
                VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1 as CFNumber)
                VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
                VTCompressionSessionPrepareToEncodeFrames(created)
            }
            guard let session, let pool = VTCompressionSessionGetPixelBufferPool(session) else { return }
            var pixel: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixel) == kCVReturnSuccess, let pixel else { return }
            CVPixelBufferLockBaseAddress(pixel, [])
            guard let context = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { CVPixelBufferUnlockBaseAddress(pixel, []); return }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            let force = time - lastKeyframe >= 1
            if force { lastKeyframe = time }
            let pts = CMTime(seconds: time, preferredTimescale: 600)
            guard VTCompressionSessionEncodeFrame(session, imageBuffer: pixel, presentationTimeStamp: pts, duration: CMTime(seconds: 1 / Double(fps), preferredTimescale: 600), frameProperties: force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil, sourceFrameRefcon: nil, infoFlagsOut: nil) == noErr else { return }
            guard VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts) == noErr else { invalidate(); reset(); return }
        }
    }

    private func append(_ sample: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sample) else { return }
        lock.lock(); defer { lock.unlock() }
        let sync = Self.isSync(sample)
        let size = CMSampleBufferGetTotalSampleSize(sample)
        guard size <= 2 * 1024 * 1024 else { samples.removeAll(); bytes = 0; return }
        let time = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        guard time >= minimumTime else { return }
        let cutoff = time - 10
        // Free complete dependent groups before allocating the incoming owned block.
        while !samples.isEmpty, (bytes + size > 2 * 1024 * 1024 || CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(samples[0])) < cutoff) {
            bytes -= CMSampleBufferGetTotalSampleSize(samples.removeFirst())
            while let first = samples.first, !Self.isSync(first) { bytes -= CMSampleBufferGetTotalSampleSize(samples.removeFirst()) }
        }
        guard !samples.isEmpty || sync, let owned = Self.ownedSample(sample) else { return }
        samples.append(owned); bytes += size
    }

    func snapshot(at time: Double) -> ReplayFrames {
        lock.lock(); defer { lock.unlock() }
        let result = samples.filter { let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)); return t >= time - 10 && t <= time }
        guard let index = result.firstIndex(where: Self.isSync) else { return ReplayFrames(samples: [], width: 0, height: 0, eventTime: time, bytes: 0) }
        let valid = Array(result[index...])
        let dimensions = valid.first.flatMap { CMSampleBufferGetFormatDescription($0) }.map(CMVideoFormatDescriptionGetDimensions)
        return ReplayFrames(samples: valid, width: Int(dimensions?.width ?? 0), height: Int(dimensions?.height ?? 0), eventTime: time, bytes: valid.reduce(0) { $0 + CMSampleBufferGetTotalSampleSize($1) })
    }

    func clear() { lock.lock(); minimumTime = CACurrentMediaTime(); samples.removeAll(); bytes = 0; lock.unlock(); queue.async { [self] in invalidate(); reset() } }
    func stop() { queue.async { [self] in stopped = true; invalidate(); reset() } }
    private func invalidate() { if let session { VTCompressionSessionInvalidate(session) }; session = nil }
    private func reset() { lock.lock(); samples.removeAll(); bytes = 0; lastKeyframe = 0; lock.unlock() }
    private static func ownedSample(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let source = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(source)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        var destination: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &destination) == noErr, let destination,
              CMBlockBufferCopyDataBytes(source, atOffset: 0, dataLength: length, destination: destination) == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample), presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample), decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sample))
        var size = length; var result: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &result) == noErr, let result else { return nil }
        if !isSync(sample), let attachments = CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true) as? [NSMutableDictionary] { attachments.first?[kCMSampleAttachmentKey_NotSync] = true }
        return result
    }

    private static func isSync(_ sample: CMSampleBuffer) -> Bool {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        return (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
    }

    static func endTime(_ frames: ReplayFrames) -> Double {
        guard let last = frames.samples.last else { return frames.eventTime }
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(last))
        let duration = CMTimeGetSeconds(CMSampleBufferGetDuration(last))
        return min(frames.eventTime, pts + (duration.isFinite && duration > 0 ? duration : 0))
    }

    static func mux(_ frames: ReplayFrames, deadline: Double, expiresAt: Date = Date().addingTimeInterval(60)) throws -> URL {
        guard let first = frames.samples.first, let format = CMSampleBufferGetFormatDescription(first) else { throw ReplayFailure.encoding }
        let expiry = expiresAt.timeIntervalSince1970 * 1000
        guard expiry.isFinite, expiry >= 0, expiry < Double(Int64.max) else { throw ReplayFailure.encoding }
        try FileManager.default.createDirectory(at: ReplayTemporaryFiles.directory, withIntermediateDirectories: true)
        let url = ReplayTemporaryFiles.directory.appendingPathComponent("\(Int64(expiry))-\(UUID().uuidString).mp4")
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: url) } }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        guard writer.canAdd(input) else { throw ReplayFailure.encoding }
        writer.add(input)
        guard writer.startWriting() else { throw ReplayFailure.encoding }
        writer.startSession(atSourceTime: .zero)
        let start = CMSampleBufferGetPresentationTimeStamp(first)
        for (index, sample) in frames.samples.enumerated() {
            while !input.isReadyForMoreMediaData {
                guard !Task.isCancelled, CACurrentMediaTime() < deadline, writer.status == .writing else { writer.cancelWriting(); throw ReplayFailure.expired }
                Thread.sleep(forTimeInterval: 0.005)
            }
            guard !Task.isCancelled, CACurrentMediaTime() < deadline else { writer.cancelWriting(); throw ReplayFailure.expired }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let end = index + 1 < frames.samples.count ? CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(frames.samples[index + 1])) : endTime(frames)
            let duration = max(0, end - CMTimeGetSeconds(pts))
            var timing = CMSampleTimingInfo(duration: CMTime(seconds: duration, preferredTimescale: 600), presentationTimeStamp: CMTimeSubtract(pts, start), decodeTimeStamp: .invalid)
            var copy: CMSampleBuffer?
            guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr,
                  let copy, input.append(copy) else { writer.cancelWriting(); throw ReplayFailure.encoding }
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + max(0, deadline - CACurrentMediaTime())) == .success, writer.status == .completed, !Task.isCancelled else { writer.cancelWriting(); throw ReplayFailure.expired }
        success = true; return url
    }
}

/// Names encode lease expiry so pruning never reads file timestamps or host directories.
enum ReplayTemporaryFiles {
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("relay-replay", isDirectory: true)
    private static let cleanup: Void = {
        DispatchQueue(label: "app.feedbackrelay.replay.cleanup", qos: .utility).async { pruneExpired(in: directory, now: Date()) }
    }()
    static func pruneOnce() { _ = cleanup }
    static func pruneExpired(in directory: URL, now: Date) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "mp4" {
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "-", maxSplits: 1)
            guard parts.count == 2, let expiry = Int64(parts[0]), expiry >= 0,
                  UUID(uuidString: String(parts[1])) != nil, Double(expiry) <= now.timeIntervalSince1970 * 1000 else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
