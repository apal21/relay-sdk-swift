# iOS agent guide

Read the host instructions and [README.md](README.md). Reuse its existing owner/window.

## Integrate

Core and RelayReplay declare iOS 15+/Swift 5.9+. Install `https://github.com/apal21/relay-sdk-swift.git` through Swift Package Manager, starting at 0.1.1. In a host Package.swift, use `.package(url: "https://github.com/apal21/relay-sdk-swift.git", from: "0.1.1")` and `.product(name: "RelaySDK", package: "relay-sdk-swift")`. Select RelaySDK and add RelayReplay only for recording. Do not copy individual Swift files.

The Swift repository is generated; do not edit its source copies. Make changes in [relay-sdk](https://github.com/apal21/relay-sdk), where `sdk/ios/Package.swift` is the canonical manifest. That source repository's root is not a Swift package. Follow README's complete local-package steps for contributor development.

Keep the complete source/resource folders, including each selected product's PrivacyInfo.xcprivacy. Do not duplicate Swift source files. Encoder availability is checked at runtime; unsupported replay must not block core events. Keep a main-actor `RelayClient`. Create `RelayConfiguration` with required teamID, relayID and publishableKey.

`send(data: Any?, from: UIWindow?, options:)` is async throws and returns RelayReceipt. The same-label JSONValue overload supports .object literals. nil becomes JSON null. Errors/cycles/stored objects normalize automatically. No presenter, diagnostic flag or converter is needed. Omitting `from` skips PNG capture and window-specific readings; replay selects its recording window independently.

## Errors, objects and retry

Inside the retained main-actor owner of relay:

```swift
import RelaySDK
var failed: (input: Any?, submissionID: String)?
func report(_ input: Any?, submissionID: String? = nil) async throws -> RelayReceipt {
    failed = nil
    do {
        return try await relay.send(data: input, options: .init(submissionID: submissionID))
    } catch let error as RelaySendError {
        if let id = error.submissionID { failed = (input, id) }
        throw error
    }
}
```

Pass caughtError directly and catch reporting failure separately from app recovery. NSError exposes domain/code/description/userInfo/underlying errors, not a throw-site stack. Use a dictionary for selected fields; computed properties/custom mirrors are skipped. Manual Retry copies/checks failed input/ID and calls report again. New occurrences omit the ID.

## Files, lifetime and changes

RelayFormData append accepts text, Data or local file URLs. Append does not throw; send validates/reads files. Keep URLs readable/unchanged and any security-scoped grant active, or copy to host cache. Data/URL outside the builder is only diagnostic data. Never delete caller files. Bodies are assembled in memory; local file allowances must suit target devices and service limits.

Cancel the send Task or destroy the client. Native captures are not masked. Keep window-specific capture and late-result cleanup; no swizzling, window replacement, first-responder ownership or motion handlers.

Edit Sources/RelaySDK; RN stages these sources. Use the README's iOS simulator tests; macOS swift test does not check UIKit. Run one build/runtime at a time and report unavailable checks.

## Local collection preview

Use optional per-send `onCollected(json, png)` for local inspection before ticket/upload/event requests. Emit it once after collection/file preparation/PNG and validation. JSON remains `{submission, formData?}` with ordered text/file descriptors, no binary/SDK URI/key; explicit caller data/context remain. Supply the actual selected PNG separately, absent when no capture or replay is configured. Reuse capture, never recapture or change transport. Swift uses a synchronous main-actor @Sendable throwing callback `(String, Data?)`; retain the Data value safely, without changing transport data.

Contain observer errors and recheck cancellation afterward. No observer means no extra preview serialization/copy. Supply it again for retries. The host owns local data/image UI and cleanup; no server echo or receipt is needed for a preview. Optional video uses recorder.preview separately, not this callback.

## Failure isolation

Keep operational failures in the existing async error/result path; never convert a failed delivery into a receipt. Avoid SDK-owned traps and keep optional capture/diagnostics best effort. Invalid setup validation remains explicit. Add no error UI, console logging, automatic retries or blanket suppression of host errors.

## Contract and safety rules

- Bind `teamId`/`relayId` at creation. Use one client per destination, at most four active sends per client. When replacing a client, clear its owner's saved retry state.
- `send` preserves ordinary JSON. Errors, cycles and other non-JSON values get a size-limited diagnostic summary. Valid JSON over a byte/depth/node limit must fail, never silently truncate. No diagnostic flag, converter or extra send method.
- POST to `/v1/sdk/teams/{teamId}/relays/{relayId}` with `X-Relay-Key`. Use the actual body type: JSON envelope is `application/json`; form data is multipart with a generated boundary. Each file part has its own MIME type.
- Preserve form order/repeats/binary. Reject caller `_relay_` names; append `_relay_metadata` JSON with `kind: data` and no `data` member. Captured screenshots use their separate `/uploads` flow.
- There is no settings GET. RelayConfiguration.uploadLimits is local: 10 files/3 MiB each/total by default; configured values may raise/lower them. Any zero disables file parts. Check count/size before file reads and networking; the server still enforces its own policy.
- Keep the README's resource bounds: JSON/context 64 KiB each, metadata 128 KiB, diagnostics 32 KiB, multipart 1,000 caller parts/64 KiB names+text and screenshot 8 MiB/5-second capture budget. These are separate from file policy.
- Context replaces rather than merges and is copied per send. Cancel old-user work before clearing identity context. Global capture restrictions win over per-send enabling.
- Only diagnostic summaries redact common credential keys. Exact JSON, context, fields/files and screenshots are not automatically redacted. Keep app error recovery separate from reporting failure.

The app owns all UI and file selection. Add no UI, global error interception, gestures, permissions or runtime dependency. The optional addon alone owns its bounded in-memory recording/media worker. Preserve required resources/notices. The SDK uses the [Apache License 2.0](LICENSE). Include the license and preserve third-party notices when distributing it. Do not publish unless requested.

## Optional replay

Keep automatic-rate behavior and threshold changes aligned with the [automatic FPS rules](https://github.com/apal21/relay-sdk/blob/main/sdk/CONTRACT.md#automatic-fps-rules). Do not claim identical iOS/Android/web policies or equate the selected target with measured throughput.

RelayReplay is a separate Swift product; RelaySDK contains only provider hooks. Keep VideoRecorder.swift independent of RelaySDK so the React Native addon can reuse it without native delivery. The native adapter owns replay HTTP through the package-shared bounded Foundation transport.

Create one RelayReplayRecorder(fps: nil) and pass it to RelayClient(configuration: ..., replay: recorder). nil/invalid FPS uses automatic 1–5; fixed 1–10 is supported. setWindow selects the foreground app window; otherwise discover only an unambiguous key window. Share one recorder only across the same backend/team/app. Disabled capture must never start a recorder or reuse a captured clip on retry. Replay replaces PNG for attached clients.

Freeze before input inspection. Send the event first and return its normal receipt, then run best-effort media work independently. Register omissions rather than failing accepted events. No automatic retries, audio or gestures. An explicit retry reuses original history for its original 60-second lease; unknown retry IDs never capture newer history.

Keep real H.264 keyframe boundaries, ten-second maximum age, 2 MiB compressed ring, 8 MiB encoded retention/file/upload-body budget, four leases, one 30-second media worker and 720-pixel/500-kbit target. The UIKit raster and OS encoder buffers are additional bounded working memory. Clear/destroy must invalidate old callbacks and remove owned temporary MP4s. Backgrounding resets only the rolling capture epoch; preserve already frozen event clips through their original expiry. Temporary MP4s use the owned relay-replay directory and original-expiry filenames; prune only expired matching names once per process without reading file timestamps. Never delete host files. Context changes do not implicitly clear replay; call recorder.clear at the host's privacy boundary.

`RelayReplayRecorder.preview(from: UIWindow? = nil)` is async throws and returns RelayReplayPreview with optional url/omitted, byteSize/width/height/durationMs and idempotent release(). It exports existing history without event/receipt/HTTP. One preview uses the existing worker/lease/byte budgets. A host player must first copy the borrowed URL into its own cache, release the SDK clip and eventually remove its own copy. SDK clips can disappear on release, clear, destroy or original expiry. Cancellation must release pending preview ownership; add no AVKit/player code to the SDK. Native batteryLevel stays a fraction from 0 to 1 in collected data; never substitute 0 for an unavailable simulator reading.

Read-only recorder.currentFPS:Int? exposes the selected capture target, not measured/encoded/delivered FPS. Return nil when inactive/backgrounded/unavailable/destroyed; add no sampling timer or uploaded field.

Keep addon's SystemBootTime/35F9.1 privacy manifest and document host consent/recording-indicator obligations. Do not turn them into an SDK permission UI or a new masking framework. Test actual MP4 playback/duration, retry privacy restrictions, cancellation, scope isolation and resource bounds, one platform at a time.
