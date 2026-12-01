import XCTest
import AVFoundation
import UIKit
@testable import RelaySDK
@testable import RelayReplay

final class RelayDiagnosticTests: XCTestCase {
    func testScalarsAndNumberPrecision() throws {
        XCTAssertEqual(RelayDiagnostic.snapshot("hello").value, .string("hello"))
        XCTAssertEqual(RelayDiagnostic.snapshot(nil).value, .null)
        XCTAssertEqual(RelayDiagnostic.snapshot(NSNumber(value: true)).value, .bool(true))
        XCTAssertEqual(RelayDiagnostic.snapshot(NSNumber(value: 1)).value, .number(1))
        let large = try object(RelayDiagnostic.snapshot(UInt64.max))
        XCTAssertEqual((large["value"] as? [String: Any])?["value"] as? String, String(UInt64.max))
        _ = try JSONEncoder().encode(RelayDiagnostic.snapshot(Double.nan))
    }

    func testStoredFieldsCyclesAndRedaction() throws {
        let node = PayloadNode(); node.next = node
        defer { node.next = nil }
        let value = try XCTUnwrap(try object(RelayDiagnostic.snapshot(node))["value"] as? [String: Any])
        XCTAssertEqual((value["next"] as? [String: Any])?["$ref"] as? String, "#")
        XCTAssertEqual((value["password"] as? [String: Any])?["$type"] as? String, "redacted")
        XCTAssertEqual(value["tokenCount"] as? Int, 42)
        let set = try XCTUnwrap(try object(RelayDiagnostic.snapshot(Set([node])))["value"] as? [String: Any])
        let member = try XCTUnwrap((set["values"] as? [[String: Any]])?.first)
        XCTAssertEqual((member["next"] as? [String: Any])?["$ref"] as? String, "#/values/0")
    }

    func testErrorDomainCodeUserInfoAndUnderlyingCause() throws {
        let cause = NSError(domain: "Cause", code: 1, userInfo: [NSLocalizedDescriptionKey: "inner"])
        let error = NSError(domain: "Example", code: 42, userInfo: [NSLocalizedDescriptionKey: "outer", NSUnderlyingErrorKey: cause, "accessToken": "private"])
        let payload = RelayDiagnostic.snapshot(error)
        XCTAssertEqual(payload.type, "error")
        let value = try XCTUnwrap(try object(payload)["value"] as? [String: Any])
        XCTAssertEqual(value["message"] as? String, "outer")
        XCTAssertEqual(value["domain"] as? String, "Example")
        XCTAssertEqual(value["code"] as? Int, 42)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(payload), as: UTF8.self).contains("private"))
    }

    func testCustomReflectionAndCyclicObjCCollectionsAreNotExecuted() throws {
        var called = false
        let custom = UnsafeReflection { called = true }
        _ = RelayDiagnostic.snapshot(custom)
        XCTAssertFalse(called)
        let array = NSMutableArray(); array.add(array)
        defer { array.removeAllObjects() }
        _ = try JSONEncoder().encode(RelayDiagnostic.snapshot(array))
    }

    func testTraversalWireBoundsAndMixedKeyMaps() throws {
        var deep: Any = 1
        for _ in 0..<100 { deep = ["child": deep] }
        for input: Any in [deep, Array(0..<10000), String(repeating: "🙂", count: 100000)] {
            let payload = RelayDiagnostic.snapshot(input)
            XCTAssertTrue(payload.truncated)
            XCTAssertLessThanOrEqual(try JSONEncoder().encode(payload).count, 32 * 1024)
        }
        let map: [AnyHashable: Any] = [1: "one", "password": "private"]
        let encoded = try JSONEncoder().encode(RelayDiagnostic.snapshot(map))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private"))
        let value = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual((value["value"] as? [String: Any])?["$type"] as? String, "map")
        let oversizedKey: [AnyHashable: Any] = [1: "one", String(repeating: "x", count: 1_000_000): "hidden-after-long-key"]
        let bounded = RelayDiagnostic.snapshot(oversizedKey)
        XCTAssertTrue(bounded.truncated)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(bounded), as: UTF8.self).contains("hidden-after-long-key"))
        if case .string(let text) = RelayDiagnostic.snapshot(String(repeating: "a", count: 8191) + "🙂").value {
            XCTAssertLessThanOrEqual(text.utf8.count, 8192)
            XCTAssertFalse(text.contains("�"))
        } else { XCTFail("Expected a truncated string") }
    }

    private func object(_ payload: RelayDiagnostic) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
    }
}

private final class PayloadNode: Hashable {
    var next: PayloadNode?; var password = "private"; var tokenCount = 42
    static func == (lhs: PayloadNode, rhs: PayloadNode) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
private struct UnsafeReflection: CustomReflectable {
    let called: () -> Void
    var customMirror: Mirror { called(); return Mirror(reflecting: 1) }
}

@MainActor
final class RelayDiagnosticsTests: XCTestCase {
    func testInvalidViewportIsOmittedAndCaptureFailsSafely() throws {
        let window = DiagnosticWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        for bounds in [CGRect(x: 0, y: 0, width: CGFloat.nan, height: 640), CGRect(x: 0, y: 0, width: 320, height: CGFloat.infinity)] {
            window.diagnosticBounds = bounds
            let values = Diagnostics.snapshot(window: window)
            XCTAssertNil(values["viewport"])
            XCTAssertNoThrow(try JSONEncoder().encode(values))
            XCTAssertNil(ScreenshotCapture.capture(window: window, deadline: Date().addingTimeInterval(5)))
        }
        window.diagnosticBounds = .zero
        XCTAssertNotNil(Diagnostics.snapshot(window: window)["viewport"])
    }
    func testSnapshotContainsOnlyFiniteAllowlistedDiagnosticsAndRestoresBatteryMonitoring() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let wasMonitoring = UIDevice.current.isBatteryMonitoringEnabled
        let values = Diagnostics.snapshot(window: window)
        XCTAssertEqual(UIDevice.current.isBatteryMonitoringEnabled, wasMonitoring)
        let allowed: Set<String> = ["osName", "osVersion", "model", "manufacturer", "language", "viewport", "batteryLevel", "batteryState",
                                    "memoryTotalBytes", "memoryAvailableAppBytes", "processorCount", "lowPowerMode", "thermalState", "appearance",
                                    "layoutDirection", "contentSizeCategory", "displayWidthPixels", "displayHeightPixels", "displayMaxFramesPerSecond",
                                    "safeAreaInsets", "locale"]
        XCTAssertTrue(Set(values.keys).isSubset(of: allowed))
        for key in ["memoryTotalBytes", "processorCount", "displayWidthPixels", "displayHeightPixels", "displayMaxFramesPerSecond"] {
            guard case .number(let value) = values[key] else { return XCTFail("Missing numeric diagnostic: \(key)") }
            XCTAssertTrue(value.isFinite && value > 0, key)
        }
        guard case .number(let available) = values["memoryAvailableAppBytes"] else { return XCTFail("Missing app memory headroom") }
        XCTAssertTrue(available.isFinite && available >= 0)
        XCTAssertEqual(values["memoryTotalBytes"], .number(Double(ProcessInfo.processInfo.physicalMemory)))
        XCTAssertEqual(values["lowPowerMode"], .bool(ProcessInfo.processInfo.isLowPowerModeEnabled))
        XCTAssertEqual(values["locale"], .string(Locale.current.identifier))
        XCTAssertNoThrow(try JSONEncoder().encode(values))
    }

    func testEffectiveHostTraitsAndInsetsAreCopiedWithoutFollowingLaterUIChanges() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let view = DiagnosticHostView()
        view.semanticContentAttribute = .forceRightToLeft
        let values = Diagnostics.snapshot(window: window, hostView: view)
        XCTAssertEqual(values["appearance"], .string("dark"))
        XCTAssertEqual(values["layoutDirection"], .string("rtl"))
        XCTAssertEqual(values["contentSizeCategory"], .string(UIContentSizeCategory.accessibilityExtraExtraLarge.rawValue))
        XCTAssertEqual(values["safeAreaInsets"], .object(["top": .number(11), "right": .number(22), "bottom": .number(33), "left": .number(44)]))
        view.snapshotTraits = UITraitCollection(userInterfaceStyle: .light)
        view.snapshotInsets = .zero
        view.semanticContentAttribute = .forceLeftToRight
        XCTAssertEqual(values["appearance"], .string("dark"))
        XCTAssertEqual(values["layoutDirection"], .string("rtl"))
    }

    func testInvalidInsetsAndUnspecifiedTraitsAreOmitted() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        let view = DiagnosticHostView()
        view.snapshotTraits = UITraitCollection()
        view.snapshotInsets = UIEdgeInsets(top: .nan, left: 0, bottom: 0, right: 0)
        let values = Diagnostics.snapshot(window: window, hostView: view)
        XCTAssertNil(values["safeAreaInsets"])
        XCTAssertNil(values["appearance"])
        XCTAssertNil(values["contentSizeCategory"])
    }

    func testCanceledNetworkProbeCannotReturnLateMetadata() async {
        let probe = NetworkProbe()
        probe.cancel()
        probe.cancel()
        let first = await probe.run()
        let repeated = await probe.run()
        XCTAssertNil(first)
        XCTAssertNil(repeated)
        let task = Task { await Diagnostics.networkSnapshot() }
        task.cancel()
        let canceled = await task.value
        XCTAssertNil(canceled)
    }

    func testNetworkSnapshotIsBoundedAndUsesOnlyPathFlags() async throws {
        let start = Date()
        let values = await Diagnostics.networkSnapshot()
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        guard let values else { return } // A timeout is an allowed best-effort result.
        guard case .string(let type) = values["networkType"] else { return XCTFail("Missing network type") }
        XCTAssertTrue(["none", "wifi", "cellular", "ethernet", "other"].contains(type))
        if type == "none" { XCTAssertEqual(values.count, 1) }
        else {
            let flags = ["networkExpensive", "networkConstrained", "networkSupportsIPv4", "networkSupportsIPv6", "networkSupportsDNS"]
            XCTAssertEqual(values.count, flags.count + 1)
            for key in flags {
                guard case .bool = values[key] else { return XCTFail("Missing path Boolean: \(key)") }
            }
        }
        XCTAssertNoThrow(try JSONEncoder().encode(values))
    }
}

@MainActor
private final class DiagnosticHostView: UIView {
    var snapshotTraits = UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: .dark),
        UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraLarge)])
    var snapshotInsets = UIEdgeInsets(top: 11, left: 44, bottom: 33, right: 22)
    override var traitCollection: UITraitCollection { snapshotTraits }
    override var safeAreaInsets: UIEdgeInsets { snapshotInsets }
}

@MainActor
private final class DiagnosticWindow: UIWindow {
    var diagnosticBounds: CGRect?
    override var bounds: CGRect {
        get { diagnosticBounds ?? super.bounds }
        set { super.bounds = newValue }
    }
}

final class RelayValidationTests: XCTestCase {
    func testStrictJSONRoundTripsWithoutRedactingExplicitData() throws {
        let json = JSONValue.object(["password": .string("explicit"), "null": .null, "values": .array([.bool(false), .number(1.5)])])
        try StrictJSON.validate(json)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(json)), json)
    }
    func testAutomaticJSONPreservesFoundationValuesAndRejectsLimits() throws {
        let input: NSDictionary = ["password": "deliberate", "items": NSArray(array: [true, 2, NSNull(), "hello"])]
        XCTAssertEqual(try StrictJSON.value(input), .object(["password": .string("deliberate"), "items": .array([.bool(true), .number(2), .null, .string("hello")])]))
        XCTAssertNil(try StrictJSON.value(Double.nan)); XCTAssertNil(try StrictJSON.value(Date()))
        XCTAssertThrowsError(try StrictJSON.value(String(repeating: "a", count: 70000)))
        var deep: Any = 1
        for _ in 0..<33 { deep = [deep] }
        XCTAssertThrowsError(try StrictJSON.value(deep))
        let cycle = NSMutableArray(); cycle.add(cycle); defer { cycle.removeAllObjects() }
        XCTAssertNil(try StrictJSON.value(cycle))
        let dictionary = NSMutableDictionary(); dictionary["self"] = dictionary; defer { dictionary.removeAllObjects() }
        XCTAssertNil(try StrictJSON.value(dictionary))
    }
    func testRejectsNonfiniteDeepWideAndOversizedJSON() {
        var deep = JSONValue.null
        for _ in 0..<33 { deep = .array([deep]) }
        for value in [JSONValue.number(.nan), .number(.infinity), deep, .array(Array(repeating: .null, count: 10000)), .string(String(repeating: "a", count: 65536))] {
            XCTAssertThrowsError(try StrictJSON.validate(value))
        }
        XCTAssertNoThrow(try StrictJSON.validate(.string(String(repeating: "a", count: 65534))))
    }
    func testConfigurationRejectsUnsafeURLsKeysAndContext() {
        for url in ["file:///tmp/a", "https://user:pass@example.com", "https://example.com?key=value", "https://example.com#fragment"] {
            XCTAssertThrowsError(try RelayConfiguration(teamID: "team", relayID: "contact", publishableKey: "key", baseURL: URL(string: url)!))
        }
        XCTAssertThrowsError(try RelayConfiguration(teamID: "", relayID: "contact", publishableKey: "key"))
        for value in [".", ".."] {
            XCTAssertThrowsError(try RelayConfiguration(teamID: value, relayID: "contact", publishableKey: "key"))
            XCTAssertThrowsError(try RelayConfiguration(teamID: "team", relayID: value, publishableKey: "key"))
        }
        for value in ["", "\n", String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try RelayConfiguration(teamID: "team", relayID: value, publishableKey: "key"))
        }
        XCTAssertThrowsError(try RelayConfiguration(teamID: "team", relayID: "contact", publishableKey: "key\r\nBad: header"))
        XCTAssertThrowsError(try RelayConfiguration(teamID: "team", relayID: "contact", publishableKey: "key", context: ["bad": .number(.nan)]))
    }
    func testDefaultConfigurationAndEncodedRoute() throws {
        let value = try RelayConfiguration(teamID: "team /?#", relayID: "relay /?#", publishableKey: "key")
        XCTAssertEqual(value.baseURL.absoluteString, "https://api.feedbackrelay.app")
        XCTAssertEqual(try value.endpoint().absoluteString,
                       "https://api.feedbackrelay.app/v1/sdk/teams/team%20%2F%3F%23/relays/relay%20%2F%3F%23")
    }
    func testLocalUploadLimitsValidateAndDefaultWithoutRemoteSettings() throws {
        for limits in [RelayUploadLimits(maxFiles: -1), .init(maxFileBytes: -1), .init(maxTotalFileBytes: 9_007_199_254_740_992)] {
            XCTAssertThrowsError(try RelayConfiguration(teamID: "team", relayID: "contact", publishableKey: "key", uploadLimits: limits))
        }
        let config = try RelayConfiguration(teamID: "team", relayID: "contact", publishableKey: "key")
        XCTAssertEqual(config.uploadLimits.maxFiles, 10); XCTAssertEqual(config.uploadLimits.maxFileBytes, 3 * 1024 * 1024)
        XCTAssertEqual(config.uploadLimits.maxTotalFileBytes, 3 * 1024 * 1024)
    }
    func testPrivacyManifestIsPackaged() throws {
        let bundleURL = try XCTUnwrap(Bundle.main.url(forResource: "RelaySDK_RelaySDK", withExtension: "bundle"))
        let url = try XCTUnwrap(Bundle(url: bundleURL)?.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let value = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertEqual(value["NSPrivacyTracking"] as? Bool, false)
    }
}

@MainActor
final class RelayClientTests: XCTestCase {
    private var client: RelayClient!
    private var session: URLSession!
    override func tearDown() {
        client?.destroy(); session?.invalidateAndCancel(); RelayURLProtocol.handler = nil; RelayURLProtocol.onStop = nil
        super.tearDown()
    }
    private func makeClient(relayID: String = "contact", context: [String: JSONValue] = [:], screenshot: Bool = true, limits: RelayUploadLimits = .init(), replay: (any RelayReplayProvider)? = nil) throws -> RelayClient {
        let settings = URLSessionConfiguration.ephemeral; settings.protocolClasses = [RelayURLProtocol.self]
        session = URLSession(configuration: settings)
        let config = try RelayConfiguration(teamID: "team", relayID: relayID, publishableKey: "publishable", baseURL: URL(string: "https://relay.test")!,
                                            appID: "example.ios", context: context, screenshotEnabled: screenshot, uploadLimits: limits)
        client = RelayClient(configuration: config, session: session, replay: replay)
        return client
    }
    func testDataSendUsesOnlyPostRawDataAndReceiptWithoutUI() async throws {
        let client = try makeClient(); var methods: [String] = []; var submissions: [[String: Any]] = []
        RelayURLProtocol.handler = { request, transport in
            methods.append(request.httpMethod ?? "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Relay-Key"), "publishable")
            XCTAssertEqual(request.url?.path, "/v1/sdk/teams/team/relays/contact")

                let body = requestJSON(request); submissions.append(body); transport.respond(200, json: receipt(body["submissionId"] as! String))

        }
        let input = JSONValue.object(["message": .string("Hello"), "password": .string("explicit data")])
        let first = try await client.send(data: input)
        _ = try await client.send(data: .null)
        XCTAssertEqual(methods, ["POST", "POST"])
        XCTAssertEqual(submissions[0]["schemaVersion"] as? Int, 2); XCTAssertEqual(submissions[0]["kind"] as? String, "data")
        XCTAssertEqual((submissions[0]["data"] as? [String: Any])?["password"] as? String, "explicit data")
        XCTAssertNil(submissions[0]["screenshot"]); XCTAssertNil(submissions[0]["form"]); XCTAssertNil(submissions[0]["message"])
        XCTAssertEqual(first.submissionID, submissions[0]["submissionId"] as? String)
        XCTAssertEqual((submissions[0]["app"] as? [String: Any])?["id"] as? String, "example.ios")
    }
    func testUnavailableViewportStillAllowsTextSubmission() async throws {
        let client = try makeClient(); let window = DiagnosticWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.diagnosticBounds = CGRect(x: 0, y: 0, width: CGFloat.nan, height: 640)
        RelayURLProtocol.handler = { request, transport in

                let body = requestJSON(request)
                XCTAssertNil((body["device"] as? [String: Any])?["viewport"]); XCTAssertNil(body["screenshot"])
                transport.respond(200, json: receipt(body["submissionId"] as! String))

        }
        _ = try await client.send(data: "Text survives unavailable diagnostics", from: window)
    }
    func testDiagnosticNormalizesErrorAndCyclicObject() async throws {
        let client = try makeClient(relayID: "diagnostic"); var bodies: [[String: Any]] = []
        RelayURLProtocol.handler = { request, transport in
            XCTAssertEqual(request.url?.path, "/v1/sdk/teams/team/relays/diagnostic")
             let body = requestJSON(request); bodies.append(body); transport.respond(200, json: receipt(body["submissionId"] as! String))
        }
        _ = try await client.send(data: NSError(domain: "Checkout", code: 42, userInfo: ["password": "private"]))
        let node = PayloadNode(); node.next = node; defer { node.next = nil }
        _ = try await client.send(data: node)
        XCTAssertEqual(bodies[0]["kind"] as? String, "diagnostic")
        XCTAssertEqual((bodies[0]["data"] as? [String: Any])?["type"] as? String, "error")
        let normalized = try XCTUnwrap((bodies[1]["data"] as? [String: Any])?["value"] as? [String: Any])
        XCTAssertEqual((normalized["next"] as? [String: Any])?["$ref"] as? String, "#")
        XCTAssertFalse(String(describing: bodies).contains("private"))
    }
    func testSendAutomaticallyDetectsJSONErrorsStoredFieldsAndBinaryValues() async throws {
        struct Stored { let screen = "Checkout"; let count = 2 }
        let client = try makeClient(); var bodies: [[String: Any]] = []
        RelayURLProtocol.handler = { request, transport in

                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                let body = requestJSON(request); bodies.append(body); transport.respond(200, json: receipt(body["submissionId"] as! String))

        }
        _ = try await client.send(data: ["password": "deliberate"])
        _ = try await client.send(data: Stored())
        _ = try await client.send(data: Data([0, 1, 2]))
        _ = try await client.send(data: Double.infinity)
        let array = NSMutableArray(); array.add(array); defer { array.removeAllObjects() }
        let dictionary = NSMutableDictionary(); dictionary["self"] = dictionary; defer { dictionary.removeAllObjects() }
        _ = try await client.send(data: array)
        _ = try await client.send(data: dictionary)
        _ = try await client.send(data: nil)
        _ = try await client.send(data: Optional<String>.some("optional value"))
        _ = try await client.send(data: Optional<String>.none)
        XCTAssertEqual(bodies[0]["kind"] as? String, "data")
        XCTAssertEqual((bodies[0]["data"] as? [String: String])?["password"], "deliberate")
        XCTAssertEqual(bodies[1]["kind"] as? String, "diagnostic")
        let stored = try XCTUnwrap((bodies[1]["data"] as? [String: Any])?["value"] as? [String: Any])
        XCTAssertEqual(stored["screen"] as? String, "Checkout"); XCTAssertEqual(stored["count"] as? Int, 2)
        let bytes = try XCTUnwrap((bodies[2]["data"] as? [String: Any])?["value"] as? [String: Any])
        XCTAssertEqual(bytes["$type"] as? String, "bytes"); XCTAssertEqual(bytes["byteLength"] as? Int, 3)
        XCTAssertEqual(bodies[3]["kind"] as? String, "diagnostic")
        XCTAssertEqual(bodies.count, 9)
        for body in bodies[4..<6] {
            XCTAssertEqual(body["kind"] as? String, "diagnostic")
            let value = (body["data"] as? [String: Any])?["value"] as? [String: Any]
            XCTAssertNotNil(value?["$type"] as? String)
        }
        for body in bodies.suffix(3) { XCTAssertEqual(body["kind"] as? String, "data") }
        XCTAssertTrue(bodies[6]["data"] is NSNull)
        XCTAssertEqual(bodies[7]["data"] as? String, "optional value")
        XCTAssertTrue(bodies[8]["data"] is NSNull)
    }
    func testLocalUploadLimitsAreCheckedBeforeAnyNetworkRequest() async throws {
        let client = try makeClient(limits: .init(maxFiles: 2, maxFileBytes: 1, maxTotalFileBytes: 1))
        RelayURLProtocol.handler = { _, _ in XCTFail("Oversized files cannot start networking") }
        var form = RelayFormData(); form.append("file", data: Data([1, 2]), filename: "tiny.bin")
        do { _ = try await client.send(data: form); XCTFail("Expected configured file limit rejection") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .invalidData); XCTAssertNotNil(error.submissionID) }
    }
    func testDefaultLocalLimitsApplyToFilesAndTextForms() async throws {
        let client = try makeClient(); var posts = 0
        RelayURLProtocol.handler = { request, transport in
             posts += 1; let body = requestMetadata(request); XCTAssertNil(body["data"]); transport.respond(200, json: receipt(body["submissionId"] as! String))
        }
        var file = RelayFormData(); file.append("file", data: Data([1]), filename: "tiny.bin")
        _ = try await client.send(data: file); XCTAssertEqual(posts, 1)
        var large = RelayFormData(); large.append("file", data: Data(repeating: 1, count: 3 * 1024 * 1024 + 1), filename: "large.bin")
        do { _ = try await client.send(data: large); XCTFail("Expected fallback upload limit rejection") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .invalidData) }
        XCTAssertEqual(posts, 1)
        var text = RelayFormData(); text.append("tag", value: "one")
        _ = try await client.send(data: text); XCTAssertEqual(posts, 2)
    }
    func testLocalLimitsMayAllowFilesLargerThanThreeMiBAndBodiesLargerThanFourMiB() async throws {
        let bytes = 4 * 1024 * 1024 + 128
        let client = try makeClient(limits: .init(maxFiles: 1, maxFileBytes: bytes, maxTotalFileBytes: bytes))
        RelayURLProtocol.handler = { request, transport in
            XCTAssertEqual(request.httpMethod, "POST")
            let bodyBytes = requestBody(request); XCTAssertGreaterThan(bodyBytes.count, 4 * 1024 * 1024)
            let body = requestMetadata(request, body: bodyBytes); transport.respond(200, json: receipt(body["submissionId"] as! String))
        }
        var form = RelayFormData(); form.append("file", data: Data(repeating: 42, count: bytes), filename: "large.bin")
        _ = try await client.send(data: form)
    }
    func testInvalidInputMakesNoNetworkRequest() async throws {
        let client = try makeClient(); var collected = false
        RelayURLProtocol.handler = { _, _ in XCTFail("Invalid input must not start networking") }
        for data in [JSONValue.number(.nan), .string(String(repeating: "x", count: 70000))] {
            do { _ = try await client.send(data: data, options: .init(onCollected: { _, _ in collected = true })); XCTFail("Expected invalid-data") }
            catch let error as RelaySendError { XCTAssertEqual(error.code, .invalidData); XCTAssertNotNil(error.submissionID) }
        }
        XCTAssertFalse(collected)
        do { _ = try await client.send(data: .null, options: .init(submissionID: "bad")); XCTFail("Expected invalid-options") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .invalidOptions) }
        do {
            _ = try await client.send(data: .string(String(repeating: "a", count: 65534)),
                                      options: .init(context: ["x": .string(String(repeating: "b", count: 65526))]))
            XCTFail("Combined data/context/diagnostics must fit 128 KiB")
        } catch let error as RelaySendError { XCTAssertEqual(error.code, .invalidData) }
    }
    func testNoSettingsEndpointIsRequested() async throws {
        let client = try makeClient()
        RelayURLProtocol.handler = { request, transport in
            XCTAssertEqual(request.httpMethod, "POST")
            let body = requestJSON(request); transport.respond(200, json: receipt(body["submissionId"] as! String))
        }
        _ = try await client.send(data: .null)
    }
    func testContextIsCopiedBeforeAwaitAndPerSendContextReplacesIt() async throws {
        let client = try makeClient(context: ["initial": .bool(true)]); let waiting = expectation(description: "submission waiting")
        var held: RelayURLProtocol?; var bodies: [[String: Any]] = []
        RelayURLProtocol.handler = { request, transport in
            XCTAssertEqual(request.httpMethod, "POST")
            let body = requestJSON(request); bodies.append(body)
            if held == nil { held = transport; waiting.fulfill() }
            else { transport.respond(200, json: receipt(body["submissionId"] as! String)) }
        }
        let task = Task { try await client.send(data: .null) }
        await fulfillment(of: [waiting], timeout: 2)
        try client.setContext(["later": .bool(true)]); held?.respond(200, json: receipt(bodies[0]["submissionId"] as! String))
        _ = try await task.value
        _ = try await client.send(data: .null, options: .init(context: ["only": .bool(true)]))
        client.clearContext(); _ = try await client.send(data: .null)
        XCTAssertEqual((bodies[0]["context"] as? [String: Bool]), ["initial": true])
        XCTAssertEqual((bodies[1]["context"] as? [String: Bool]), ["only": true])
        XCTAssertEqual((bodies[2]["context"] as? [String: Bool]), [:])
    }
    func testDiagnosticFormattingCannotChangeSubmissionContextOrInvocationTime() async throws {
        let client = try makeClient(context: ["userId": .string("original-user")])
        var formattedAt: Date?; var body: [String: Any] = [:]
        let error = CallbackError {
            formattedAt = Date()
            try! client.setContext(["userId": .string("different-user")])
        }
        RelayURLProtocol.handler = { request, transport in
             body = requestJSON(request); transport.respond(200, json: receipt(body["submissionId"] as! String))
        }
        _ = try await client.send(data: error)
        XCTAssertNotNil(formattedAt)
        XCTAssertEqual(body["context"] as? [String: String], ["userId": "original-user"])
        let invokedAt = try XCTUnwrap(ISO8601DateFormatter().date(from: try XCTUnwrap(body["invokedAt"] as? String)))
        XCTAssertLessThanOrEqual(invokedAt, try XCTUnwrap(formattedAt))
    }
    func testFailureReturnsRetryIDAndExplicitRetryKeepsIt() async throws {
        let client = try makeClient(); let id = UUID().uuidString.lowercased(); var posts = 0
        RelayURLProtocol.handler = { request, transport in
             posts += 1; let body = requestJSON(request); XCTAssertEqual(body["submissionId"] as? String, id)
                transport.respond(posts == 1 ? 503 : 200, json: posts == 1 ? [:] : receipt(id))
        }
        do { _ = try await client.send(data: .null, options: .init(submissionID: id)); XCTFail("Expected failure") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .delivery); XCTAssertEqual(error.submissionID, id) }
        let result = try await client.send(data: .null, options: .init(submissionID: id))
        XCTAssertEqual(result.submissionID, id); XCTAssertEqual(posts, 2)
    }
    func testCancellationStopsOnlyItsOperationAndReleasesCapacity() async throws {
        let client = try makeClient(relayID: "wait"); let started = expectation(description: "four requests"); started.expectedFulfillmentCount = 4
        let stopped = expectation(description: "cancelled network requests"); stopped.expectedFulfillmentCount = 4
        RelayURLProtocol.handler = { _, _ in started.fulfill() }
        RelayURLProtocol.onStop = { stopped.fulfill() }
        let tasks = (0..<4).map { _ in Task { try await client.send(data: .null) } }
        await fulfillment(of: [started], timeout: 2)
        do { _ = try await client.send(data: .null); XCTFail("Expected busy") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .busy) }
        tasks[0].cancel()
        do { _ = try await tasks[0].value; XCTFail("Expected cancelled") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .cancelled) }
        client.destroy()
        for task in tasks.dropFirst() { do { _ = try await task.value; XCTFail("Expected cancelled") } catch let error as RelaySendError { XCTAssertEqual(error.code, .cancelled) } }
        await fulfillment(of: [stopped], timeout: 2)
        do { _ = try await client.send(data: .null); XCTFail("Destroyed client cannot send") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .destroyed) }
        let id = UUID().uuidString.lowercased(); var inspected = false
        do { _ = try await client.send(data: CallbackError { inspected = true }, options: .init(submissionID: id)); XCTFail("Destroyed client cannot send") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .destroyed); XCTAssertEqual(error.submissionID, id) }
        XCTAssertFalse(inspected)
    }
    func testCancelledCallerDoesNotStartRequest() async throws {
        let client = try makeClient()
        RelayURLProtocol.handler = { _, _ in XCTFail("Cancelled caller cannot request") }
        let task = Task { try await client.send(data: .null) }; task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch let error as RelaySendError { XCTAssertEqual(error.code, .cancelled) }
    }
    func testCollectedSnapshotExistsBeforeUnreachableDeliveryWithoutSDKCredentials() async throws {
        let client = try makeClient(context: ["screen": .string("Checkout")], screenshot: false)
        var snapshot: [String: Any] = [:]; var calls = 0
        RelayURLProtocol.handler = { request, transport in
            XCTAssertEqual(calls, 1)
            XCTAssertEqual((snapshot["submission"] as? [String: Any])?["submissionId"] as? String, requestJSON(request)["submissionId"] as? String)
            transport.client?.urlProtocol(transport, didFailWithError: URLError(.cannotConnectToHost))
        }
        do {
            _ = try await client.send(data: ["message": "offline"], options: .init(onCollected: { json, png in
                calls += 1; snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
                XCTAssertNil(png)
                XCTAssertFalse(json.contains("publishable")); XCTAssertFalse(json.contains("relay.test"))
            }))
            XCTFail("Expected delivery failure")
        } catch let error as RelaySendError { XCTAssertEqual(error.code, .delivery) }
        XCTAssertEqual(calls, 1); XCTAssertEqual(Set(snapshot.keys), ["submission"])
        let submission = try XCTUnwrap(snapshot["submission"] as? [String: Any])
        XCTAssertEqual((submission["data"] as? [String: String])?["message"], "offline")
        XCTAssertEqual(submission["context"] as? [String: String], ["screen": "Checkout"])
        XCTAssertNotNil(submission["device"]); XCTAssertNil(submission["screenshot"])
    }
    func testCollectedMultipartUsesDescriptorsAndCannotMutatePreparedBytesOrContext() async throws {
        let client = try makeClient(context: ["userId": .string("original")], screenshot: false)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([0, 1, 2]).write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        var form = RelayFormData(); form.append("tag", value: "one"); form.append("tag", value: "two")
        form.append("attachment", data: Data([255, 0]), filename: "bytes.bin"); form.append("attachment", file: url, filename: "notes.bin", mimeType: "text/plain")
        var snapshot: [String: Any] = [:]
        RelayURLProtocol.handler = { request, transport in
            let boundary = (request.value(forHTTPHeaderField: "Content-Type") ?? "").components(separatedBy: "boundary=").last ?? ""
            let parts = multipartParts(requestBody(request), boundary: boundary)
            XCTAssertEqual(parts.count, 5); XCTAssertEqual(parts[2].body, Data([255, 0])); XCTAssertEqual(parts[3].body, Data([0, 1, 2]))
            let metadata = requestMetadata(request)
            XCTAssertEqual(metadata["context"] as? [String: String], ["userId": "original"])
            transport.respond(200, json: receipt(metadata["submissionId"] as! String))
        }
        _ = try await client.send(data: form, options: .init(onCollected: { json, png in
            XCTAssertNil(png)
            snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            XCTAssertFalse(json.contains(url.path)); XCTAssertFalse(json.contains("publishable"))
            try client.setContext(["userId": .string("changed")]); form.append("late", value: "must not be sent")
            try Data([9]).write(to: url)
        }))
        let fields = try XCTUnwrap(snapshot["formData"] as? [[String: Any]])
        XCTAssertEqual(fields.compactMap { $0["name"] as? String }, ["tag", "tag", "attachment", "attachment"])
        XCTAssertEqual(fields.prefix(2).compactMap { $0["value"] as? String }, ["one", "two"])
        XCTAssertEqual(fields[2]["file"] as? [String: AnyHashable], ["name": "bytes.bin", "mimeType": "application/octet-stream", "byteSize": 2])
        XCTAssertEqual(fields[3]["file"] as? [String: AnyHashable], ["name": "notes.bin", "mimeType": "text/plain", "byteSize": 3])
        XCTAssertNil((snapshot["submission"] as? [String: Any])?["data"])
    }
    func testCollectedCallbackThrowIsIgnoredAndNilCallbackLeavesDeliveryUnchanged() async throws {
        let client = try makeClient(screenshot: false); var callbacks = 0; var posts = 0
        RelayURLProtocol.handler = { request, transport in
            posts += 1; let body = requestJSON(request)
            XCTAssertEqual(body["data"] as? String, "value"); XCTAssertNil(body["onCollected"])
            transport.respond(200, json: receipt(body["submissionId"] as! String))
        }
        _ = try await client.send(data: "value", options: .init(onCollected: { _, _ in callbacks += 1; throw NSError(domain: "Host callback", code: 1) }))
        _ = try await client.send(data: "value")
        XCTAssertEqual(callbacks, 1); XCTAssertEqual(posts, 2)
    }
    func testCollectedCallbackCancellationAndDestroyPreventHTTP() async throws {
        for destroy in [false, true] {
            let client = try makeClient(screenshot: false); var calls = 0
            RelayURLProtocol.handler = { _, _ in XCTFail("Cancelled collection must not request an upload or event") }
            var task: Task<RelayReceipt, Error>?
            let options = RelaySendOptions(onCollected: { _, _ in calls += 1; if destroy { client.destroy() } else { task?.cancel() } })
            task = Task { try await client.send(data: "value", options: options) }
            do { _ = try await task!.value; XCTFail("Expected cancellation") }
            catch let error as RelaySendError { XCTAssertEqual(error.code, .cancelled) }
            XCTAssertEqual(calls, 1)
            client.destroy()
        }
    }
    func testCollectedScreenshotDescriptorPrecedesFailedTicketRequest() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first { $0.isKeyWindow }; let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController(); window.rootViewController?.view.backgroundColor = .systemBlue; window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKeyAndVisible() }
        let client = try makeClient(); var calls = 0; var snapshot: [String: Any] = [:]; var retainedPNG: Data?
        RelayURLProtocol.handler = { request, transport in
            XCTAssertEqual(calls, 1); XCTAssertTrue(request.url?.path.hasSuffix("/uploads") == true)
            let screenshot = (snapshot["submission"] as? [String: Any])?["screenshot"] as? [String: Any]
            XCTAssertEqual(screenshot?["mimeType"] as? String, "image/png"); XCTAssertGreaterThan(screenshot?["byteSize"] as? Int ?? 0, 0)
            XCTAssertNil(screenshot?["data"]); transport.respond(503)
        }
        do {
            _ = try await client.send(data: "value", from: window, options: .init(onCollected: { json, png in
                calls += 1; snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
                retainedPNG = png
                XCTAssertNotNil(png.flatMap(UIImage.init(data:)))
                var localCopy = png; localCopy?.removeAll()
                XCTAssertGreaterThan(png?.count ?? 0, 0)
            }))
            XCTFail("Expected ticket failure")
        } catch let error as RelaySendError { XCTAssertEqual(error.code, .delivery) }
        XCTAssertEqual(calls, 1); XCTAssertNotNil(retainedPNG.flatMap(UIImage.init(data:)))
    }
    func testReplayFreezesBeforeNormalizationAndOnlyStartsAfterReceipt() async throws {
        let provider = ReplayProviderStub()
        let client = try makeClient(replay: provider)
        var formatted = false
        RelayURLProtocol.handler = { request, transport in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(provider.lease.accepts, 0)
            let body = requestJSON(request); XCTAssertNil(body["screenshot"])
            transport.respond(200, json: receipt(body["submissionId"] as! String))
        }
        let error = CallbackError { formatted = true; XCTAssertEqual(provider.freezes.count, 1) }
        let result = try await client.send(data: error)
        XCTAssertTrue(formatted); XCTAssertEqual(provider.freezes.first?.0, result.submissionID)
        XCTAssertEqual(provider.lease.accepts, 1); XCTAssertEqual(provider.lease.cancels, 0)
        client.destroy(); XCTAssertTrue(provider.detached)
    }
    func testExplicitTaskCancellationDiscardsNativeLeaseWhileDeliveryFailureKeepsIt() async throws {
        let recorder = RelayReplayRecorder(); defer { recorder.destroy() }
        let native = try XCTUnwrap(Mirror(reflecting: recorder).children.first { $0.label == "native" }?.value as? RelayVideoRecorder)
        func leaseCount() -> Int { Mirror(reflecting: native).children.first { $0.label == "leases" }.map { Mirror(reflecting: $0.value).children.count } ?? 0 }
        let client = try makeClient(replay: recorder)
        RelayURLProtocol.handler = { _, transport in transport.respond(503) }
        do { _ = try await client.send(data: .null); XCTFail("Expected delivery failure") } catch {}
        XCTAssertEqual(leaseCount(), 1)
        let started = expectation(description: "cancellable event request")
        RelayURLProtocol.handler = { _, _ in started.fulfill() }
        let task = Task { try await client.send(data: .null) }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(leaseCount(), 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .cancelled) }
        XCTAssertEqual(leaseCount(), 1)
    }
    func testReplayFailureRetainsLeaseAndRetryKeepsOriginalIDAndPrivacyRestriction() async throws {
        let provider = ReplayProviderStub(); let client = try makeClient(screenshot: false, replay: provider)
        let id = UUID().uuidString.lowercased()
        RelayURLProtocol.handler = { _, transport in transport.respond(503) }
        do { _ = try await client.send(data: .null, options: .init(submissionID: id, screenshotEnabled: true)); XCTFail("Expected failure") } catch {}
        XCTAssertEqual(provider.freezes.first?.0, id); XCTAssertEqual(provider.freezes.first?.1, true)
        XCTAssertEqual(provider.freezes.first?.2, false); XCTAssertEqual(provider.lease.cancels, 0); XCTAssertEqual(provider.lease.accepts, 0)
    }
}
@MainActor
private final class ReplayProviderStub: RelayReplayProvider, RelayReplayAttachment {
    var freezes: [(String, Bool, Bool)] = []
    var detached = false
    let lease = ReplayLeaseStub()
    func attach(destination: RelayReplayDestination) -> (any RelayReplayAttachment)? { self }
    func freeze(submissionID: String, isRetry: Bool, allowed: Bool, window: UIWindow?) -> any RelayReplayLease { freezes.append((submissionID, isRetry, allowed)); return lease }
    func detach() { detached = true }
}
@MainActor
private final class ReplayLeaseStub: RelayReplayLease {
    var accepts = 0, cancels = 0
    func accepted() { accepts += 1 }
    func cancel() { cancels += 1 }
}
@MainActor
final class RelayDeliveryTests: XCTestCase {
    private var session: URLSession!
    override func tearDown() { session?.invalidateAndCancel(); RelayURLProtocol.handler = nil; RelayURLProtocol.onStop = nil; super.tearDown() }
    private func delivery() throws -> RelayDelivery {
        let settings = URLSessionConfiguration.ephemeral; settings.protocolClasses = [RelayURLProtocol.self]
        session = URLSession(configuration: settings)
        return RelayDelivery(configuration: try .init(teamID: "team", relayID: "contact", publishableKey: "publishable", baseURL: URL(string: "https://relay.test")!), session: session)
    }
    private func envelope(screenshot: Bool = true) -> RelayEnvelope {
        RelayEnvelope(submissionId: UUID().uuidString.lowercased(), invokedAt: "2026-11-30T00:00:00Z", kind: "data", data: .string("hello"),
                      app: .object(["id": .string("example")]), device: .object([:]), context: [:],
                      screenshot: screenshot ? RelayScreenshot(data: Data([137, 80, 78, 71]), width: 1, height: 1) : nil)
    }
    func testOversizedStreamingResponseIsCancelledBeforeEOF() async throws {
        let delivery = try delivery(); let stopped = expectation(description: "oversized stream cancelled")
        RelayURLProtocol.onStop = { stopped.fulfill() }
        RelayURLProtocol.handler = { request, transport in
            transport.client?.urlProtocol(transport, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            transport.client?.urlProtocol(transport, didLoad: Data(repeating: 120, count: 64 * 1024 + 1))
            // Deliberately leave the stream open: the SDK must enforce its bound before EOF.
        }
        do { _ = try await delivery.submit(envelope(screenshot: false)); XCTFail("Expected response limit rejection") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .delivery) }
        await fulfillment(of: [stopped], timeout: 2)
    }
    func testScreenshotTicketUploadAndFinalizationAwaitReceipt() async throws {
        let delivery = try delivery(); let submission = envelope(); var steps: [String] = []
        RelayURLProtocol.handler = { request, transport in
            if request.url?.host == "storage.test" {
                steps.append("upload"); XCTAssertNil(request.value(forHTTPHeaderField: "X-Relay-Key"))
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                let body = String(decoding: requestBody(request), as: UTF8.self)
                let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
                XCTAssertTrue(contentType.hasPrefix("multipart/form-data; boundary="))
                XCTAssertTrue(body.hasPrefix("--" + String(contentType.components(separatedBy: "boundary=").last!) + "\r\n"))
                XCTAssertTrue(body.contains("Content-Type: image/png\r\n"))
                XCTAssertTrue(body.contains("filename=\"relay.png\"")); XCTAssertTrue(body.contains("policy"))
                transport.respond(204)
            } else if request.url?.path.hasSuffix("/uploads") == true {
                steps.append("ticket"); let body = requestJSON(request)
                XCTAssertEqual(body["submissionId"] as? String, submission.submissionId)
                XCTAssertEqual((body["screenshot"] as? [String: Any])?["byteSize"] as? Int, 4)
                transport.respond(200, json: uploadTicket())
            } else {
                steps.append("final"); let body = requestJSON(request)
                XCTAssertEqual(body["uploadId"] as? String, "upload-ticket"); XCTAssertNotNil(body["screenshot"])
                transport.respond(200, json: receipt(submission.submissionId))
            }
        }
        let result = try await delivery.submit(submission)
        XCTAssertEqual(result.submissionID, submission.submissionId); XCTAssertEqual(steps, ["ticket", "upload", "final"])
    }
    func testMultipartPreservesOrderRepeatedNamesAndFileBytesWithoutJSONData() async throws {
        let delivery = try delivery(); var submission = envelope(screenshot: false)
        submission = RelayEnvelope(submissionId: submission.submissionId, invokedAt: submission.invokedAt, kind: "data", data: nil,
                                   app: submission.app, device: submission.device, context: submission.context)
        let binary = Data([0, 255, 13, 10, 42]); let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try binary.write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        var form = RelayFormData(); form.append("tag", value: "one"); form.append("file", file: url, filename: "quote\".bin")
        form.append("tag", value: "two"); form.append("file", data: binary, filename: "copy.bin")
        let prepared = try await form.prepared(limits: testUploadLimits())
        RelayURLProtocol.handler = { request, transport in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Relay-Key"), "publishable")
            let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
            XCTAssertTrue(contentType.hasPrefix("multipart/form-data; boundary="))
            let boundary = String(contentType.components(separatedBy: "boundary=").last!)
            let parts = multipartParts(requestBody(request), boundary: boundary)
            XCTAssertEqual(parts.count, 5)
            guard parts.count == 5 else { transport.respond(500); return }
            XCTAssertTrue(parts[0].headers.contains("name=\"tag\"")); XCTAssertEqual(parts[0].body, Data("one".utf8))
            XCTAssertTrue(parts[1].headers.contains("filename=\"quote%22.bin\"")); XCTAssertEqual(parts[1].body, binary)
            XCTAssertTrue(parts[1].headers.contains("Content-Type: application/octet-stream"))
            XCTAssertEqual(parts[2].body, Data("two".utf8)); XCTAssertEqual(parts[3].body, binary)
            XCTAssertTrue(parts[4].headers.contains("name=\"_relay_metadata\""))
            let metadata = (try? JSONSerialization.jsonObject(with: parts[4].body)) as? [String: Any]
            XCTAssertNil(metadata?["data"]); XCTAssertEqual(metadata?["kind"] as? String, "data")
            transport.respond(200, json: receipt(submission.submissionId))
        }
        _ = try await delivery.submit(submission, form: prepared)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
    func testFailedUploadNeverPostsTextOnlyOrFinalizes() async throws {
        let delivery = try delivery(); var requests = 0
        RelayURLProtocol.handler = { request, transport in
            requests += 1
            if request.url?.path.hasSuffix("/uploads") == true { transport.respond(200, json: uploadTicket()) }
            else { XCTAssertEqual(request.url?.host, "storage.test"); transport.respond(503) }
        }
        do { _ = try await delivery.submit(envelope()); XCTFail("Expected upload failure") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .delivery) }
        XCTAssertEqual(requests, 2)
    }
    func testAcceptedDuplicateSkipsBinaryUploadAndFinalization() async throws {
        let delivery = try delivery(); let submission = envelope(); var requests = 0
        RelayURLProtocol.handler = { request, transport in
            requests += 1; XCTAssertTrue(request.url!.path.hasSuffix("/uploads"))
            transport.respond(200, json: receipt(submission.submissionId))
        }
        _ = try await delivery.submit(submission); XCTAssertEqual(requests, 1)
    }
    func testMalformedTicketAndReceiptFailClosed() async throws {
        let delivery = try delivery()
        for value in [uploadTicket(url: "file:///tmp/image"), uploadTicket(expiry: "not-a-timestamp"), uploadTicket(fields: ["bad\r\nheader": "value"])] {
            RelayURLProtocol.handler = { request, transport in XCTAssertTrue(request.url!.path.hasSuffix("/uploads")); transport.respond(200, json: value) }
            do { _ = try await delivery.submit(envelope()); XCTFail("Expected ticket rejection") } catch let error as RelaySendError { XCTAssertEqual(error.code, .delivery) }
        }
        RelayURLProtocol.handler = { _, transport in transport.respond(200, json: receipt(UUID().uuidString)) }
        do { _ = try await delivery.submit(envelope(screenshot: false)); XCTFail("Expected mismatch") } catch let error as RelaySendError { XCTAssertEqual(error.code, .delivery) }
    }
    func testUploadTicketDoesNotDependOnDeviceClock() async throws {
        let delivery = try delivery(); let submission = envelope(); var uploaded = false
        RelayURLProtocol.handler = { request, transport in
            if request.url!.path.hasSuffix("/uploads") { transport.respond(200, json: uploadTicket(expiry: "2000-01-01T00:00:00.000Z")) }
            else if request.url?.host == "storage.test" { uploaded = true; transport.respond(204) }
            else { transport.respond(200, json: receipt(submission.submissionId)) }
        }
        let result = try await delivery.submit(submission)
        XCTAssertTrue(uploaded); XCTAssertEqual(result.submissionID, submission.submissionId)
    }
    func testCaptureDeadlineAndInvisibleHostProduceNoImage() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        XCTAssertNil(ScreenshotCapture.capture(window: window, deadline: Date().addingTimeInterval(-1)))
        XCTAssertNil(RelayNativeSupport.capture(window: window, deadline: Date().addingTimeInterval(5)))
        let extreme = DiagnosticWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        extreme.diagnosticBounds = CGRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.leastNonzeroMagnitude)
        XCTAssertNil(ScreenshotCapture.capture(window: extreme, deadline: Date().addingTimeInterval(5)))
        extreme.diagnosticBounds = CGRect(x: CGFloat.nan, y: 0, width: 320, height: 640)
        XCTAssertNil(ScreenshotCapture.capture(window: extreme, deadline: Date().addingTimeInterval(5)))
    }
    func testScreenshotSizeFailureMakesNoRequest() async throws {
        let delivery = try delivery(); var value = envelope()
        value.screenshot = RelayScreenshot(data: Data(repeating: 1, count: 8 * 1024 * 1024 + 1), width: 1, height: 1)
        RelayURLProtocol.handler = { _, _ in XCTFail("Oversized image cannot request upload") }
        do { _ = try await delivery.submit(value); XCTFail("Expected size error") }
        catch let error as RelaySendError { XCTAssertEqual(error.code, .screenshotTooLarge) }
    }
}

private final class CallbackError: NSError, @unchecked Sendable {
    let onRead: () -> Void
    init(onRead: @escaping () -> Void) { self.onRead = onRead; super.init(domain: "Example", code: 1) }
    required init?(coder: NSCoder) { fatalError("Not used") }
    override var localizedDescription: String { onRead(); return "Example error" }
}


private func receipt(_ id: String) -> [String: Any] {
    ["receipt": ["id": "accepted-event", "submissionId": id, "receivedAt": "2026-11-30T00:00:00.123Z"]]
}
private func uploadTicket(url: String = "https://storage.test/pending", expiry: String = "2099-01-01T00:00:00.000Z", fields: [String: String] = ["policy": "policy-value"]) -> [String: Any] {
    ["uploadId": "upload-ticket", "url": url, "fields": fields, "expiresAt": expiry]
}
private func requestJSON(_ request: URLRequest) -> [String: Any] { (try? JSONSerialization.jsonObject(with: requestBody(request))) as? [String: Any] ?? [:] }
private func requestMetadata(_ request: URLRequest, body: Data? = nil) -> [String: Any] {
    let type = request.value(forHTTPHeaderField: "Content-Type") ?? ""
    guard type.hasPrefix("multipart/"), let boundary = type.components(separatedBy: "boundary=").last,
          let data = multipartParts(body ?? requestBody(request), boundary: boundary).last?.body else { return requestJSON(request) }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}
private func requestBody(_ request: URLRequest) -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open(); defer { stream.close() }
    var result = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; result.append(buffer, count: count) }
    return result
}
private final class RelayURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest, RelayURLProtocol) -> Void)?
    static var onStop: (() -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.handler?(request, self) }
    override func stopLoading() { Self.onStop?() }
    func respond(_ status: Int, json: [String: Any]? = nil) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        if let json { client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func multipartParts(_ data: Data, boundary: String) -> [(headers: String, body: Data)] {
    let start = Data("--\(boundary)\r\n".utf8); let divider = Data("\r\n\r\n".utf8); let end = Data("\r\n--\(boundary)".utf8)
    var offset = data.startIndex; var result: [(String, Data)] = []
    while let part = data.range(of: start, in: offset..<data.endIndex),
          let headers = data.range(of: divider, in: part.upperBound..<data.endIndex),
          let tail = data.range(of: end, in: headers.upperBound..<data.endIndex) {
        result.append((String(decoding: data[part.upperBound..<headers.lowerBound], as: UTF8.self), Data(data[headers.upperBound..<tail.lowerBound])))
        offset = tail.lowerBound + 2
    }
    return result
}

final class RelayFormDataTests: XCTestCase {
    func testFilePreparationRefreshesCallerCachedMetadata() async throws {
        var url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bytes = Data([1, 2, 3]); try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        url.setTemporaryResourceValue(9999, forKey: .fileSizeKey)
        url.setTemporaryResourceValue(true, forKey: .isRegularFileKey)
        var form = RelayFormData(); form.append("file", file: url, filename: "cached.bin")
        let prepared = try await form.prepared(limits: .init(maxFiles: 1, maxFileBytes: bytes.count, maxTotalFileBytes: bytes.count))
        guard let part = prepared.parts.first, case .data(let value, _, _) = part.content else { return XCTFail("Expected prepared file bytes") }
        XCTAssertEqual(value, bytes)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    func testReservedFieldsBadHeadersLimitsAndUnreadableFilesFail() async throws {
        var values: [RelayFormData] = []
        var reserved = RelayFormData(); reserved.append("_relay_metadata", value: "unsafe"); values.append(reserved)
        var header = RelayFormData(); header.append("bad\r\nname", value: "unsafe"); values.append(header)
        var filename = RelayFormData(); filename.append("file", data: Data(), filename: "bad\0name"); values.append(filename)
        var mime = RelayFormData(); mime.append("file", data: Data(), filename: "valid.bin", mimeType: "text/plain\r\nX-Evil: true"); values.append(mime)
        var oversizedName = RelayFormData(); oversizedName.append(String(repeating: "x", count: 129), value: "x"); values.append(oversizedName)
        var text = RelayFormData(); text.append("text", value: String(repeating: "x", count: 65536)); values.append(text)
        var files = RelayFormData(); for _ in 0..<11 { files.append("file", data: Data(), filename: "empty.bin") }; values.append(files)
        var large = RelayFormData(); large.append("file", data: Data(repeating: 0, count: 3 * 1024 * 1024 + 1), filename: "large.bin"); values.append(large)
        var missing = RelayFormData(); missing.append("file", file: URL(fileURLWithPath: "/missing/" + UUID().uuidString)); values.append(missing)
        for value in values {
            do { _ = try await value.prepared(limits: testUploadLimits()); XCTFail("Expected invalid multipart data") }
            catch let error as RelaySendError { XCTAssertEqual(error.code, .invalidData) }
        }
    }
    func testCancelledPreparationCannotReadOrUploadFiles() async {
        var form = RelayFormData(); form.append("file", data: Data([1]), filename: "small.bin")
        let task = Task { try await form.prepared(limits: testUploadLimits()) }; task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
    }
    func testZeroAndCombinedLocalLimitsRejectFiles() async throws {
        var form = RelayFormData(); form.append("file", data: Data([1]), filename: "one.bin"); form.append("file", data: Data([2]), filename: "two.bin")
        for limits in [RelayUploadLimits(maxFiles: 0, maxFileBytes: 2, maxTotalFileBytes: 2),
                       .init(maxFiles: 2, maxFileBytes: 0, maxTotalFileBytes: 2),
                       .init(maxFiles: 2, maxFileBytes: 2, maxTotalFileBytes: 0),
                       .init(maxFiles: 2, maxFileBytes: 2, maxTotalFileBytes: 1)] {
            do { _ = try await form.prepared(limits: limits); XCTFail("Expected local limit rejection") }
            catch let error as RelaySendError { XCTAssertEqual(error.code, .invalidData) }
        }
    }
}

private func testUploadLimits() -> RelayUploadLimits { .init(maxFiles: 10, maxFileBytes: 3 * 1024 * 1024, maxTotalFileBytes: 3 * 1024 * 1024) }

@MainActor
final class RelayReplayTests: XCTestCase {
    func testCurrentFPSIsLocalSelectedRateAndUnavailableWithoutEligibleCapture() throws {
        for fixed: Int? in [nil, 3] {
            let recorder = RelayReplayRecorder(fps: fixed)
            XCTAssertNil(recorder.currentFPS)
            let disabled = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "team", relayID: "disabled", publishableKey: "key", screenshotEnabled: false))))
            XCTAssertNil(recorder.currentFPS)
            let enabled = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "team", relayID: "active", publishableKey: "key"))))
            if let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow && !$0.isHidden }) {
                recorder.setWindow(window); XCTAssertEqual(recorder.currentFPS, fixed ?? 1)
            }
            let hidden = UIWindow(); recorder.setWindow(hidden); XCTAssertNil(recorder.currentFPS)
            recorder.destroy(); XCTAssertNil(recorder.currentFPS)
            enabled.detach(); disabled.detach()
        }
    }

    func testExpiredBorrowedPreviewDoesNotBlockANewLocalPreview() async throws {
        let recorder = RelayReplayRecorder(); defer { recorder.destroy() }
        let attachment = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "team", relayID: "offline", publishableKey: "key"))))
        defer { attachment.detach() }
        let previous = try await recorder.preview()
        let native = try XCTUnwrap(Mirror(reflecting: recorder).children.first { $0.label == "native" }?.value as? RelayVideoRecorder)
        let id = try XCTUnwrap(Mirror(reflecting: previous).children.first { $0.label == "leaseID" }?.value as? UUID)
        let expiry = try XCTUnwrap(native.deadline(leaseID: id)); XCTAssertNil(native.deadline(leaseID: id, now: expiry.addingTimeInterval(0.001)))
        let next = try await recorder.preview(); XCTAssertNotEqual(next.omitted, "replay-busy")
        previous.release(); next.release()
    }

    func testOfflinePreviewBorrowsOneLeaseAndReleaseAllowsAnotherWithoutSending() async throws {
        let recorder = RelayReplayRecorder(); defer { recorder.destroy() }
        let attachment = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "team", relayID: "offline", publishableKey: "key", baseURL: URL(string: "http://127.0.0.1:1")!))))
        defer { attachment.detach() }
        let first = try await recorder.preview()
        XCTAssertNil(first.url); XCTAssertEqual(first.omitted, "history-unavailable"); XCTAssertEqual(first.byteSize, 0)
        let busy = try await recorder.preview(); XCTAssertEqual(busy.omitted, "replay-busy"); busy.release()
        first.release(); first.release()
        let next = try await recorder.preview(); XCTAssertNotEqual(next.omitted, "replay-busy"); next.release()
    }
    func testPreviewClearAndCancellationCannotKeepOrReleaseANewerBorrowedLease() async throws {
        let recorder = RelayReplayRecorder(); defer { recorder.destroy() }
        let attachment = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "team", relayID: "offline", publishableKey: "key"))))
        defer { attachment.detach() }
        let cancelled = Task { try await recorder.preview() }; cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Expected preview cancellation") } catch is CancellationError {}
        let previous = try await recorder.preview(); recorder.clear()
        let current = try await recorder.preview(); previous.release()
        let busy = try await recorder.preview(); XCTAssertEqual(busy.omitted, "replay-busy"); busy.release()
        current.release(); recorder.destroy()
        let destroyed = try await recorder.preview(); XCTAssertEqual(destroyed.omitted, "recorder-unavailable"); destroyed.release()
    }
    func testPreviewRebindsEligibleAttachmentAfterPreviousRecorderRetires() async throws {
        let retiring = RelayVideoRecorder(); _ = try XCTUnwrap(retiring.attach(scope: "old"))
        let recorder = RelayReplayRecorder(); defer { recorder.destroy(); retiring.destroy() }
        let attachment = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "new-team", relayID: "offline", publishableKey: "key"))))
        defer { attachment.detach() }
        let busy = try await recorder.preview(); XCTAssertEqual(busy.omitted, "replay-busy"); busy.release()
        retiring.destroy()
        try await Task.sleep(nanoseconds: 10_000_000)
        let native = try XCTUnwrap(Mirror(reflecting: recorder).children.first { $0.label == "native" }?.value as? RelayVideoRecorder)
        let enabled = Mirror(reflecting: native).children.first { $0.label == "attachments" }?.value as? [UUID: Bool]
        XCTAssertEqual(enabled?.values.filter { $0 }.count, 1, "Ownership release must start capture before the first preview action")
        let preview = try await recorder.preview(); XCTAssertNotEqual(preview.omitted, "replay-busy"); XCTAssertNotEqual(preview.omitted, "recorder-unavailable"); preview.release()
    }

    func testReplayCaptureSkipsNonfiniteScaleFromSubnormalBounds() {
        for bounds in [CGRect(x: 0, y: 0, width: CGFloat.leastNonzeroMagnitude, height: 1), CGRect(x: 0, y: 0, width: 1, height: CGFloat.leastNonzeroMagnitude)] {
            XCTAssertNil(RelayVideoRecorder.captureScale(bounds: bounds, size: CGSize(width: 2, height: 2)))
        }
        XCTAssertEqual(RelayVideoRecorder.captureScale(bounds: CGRect(x: 0, y: 0, width: 320, height: 640), size: CGSize(width: 360, height: 720)), CGSize(width: 1.125, height: 1.125))
    }

    func testRejectedAndCaptureDisabledAttachmentsCannotRedirectSharedWindow() throws {
        let recorder = RelayReplayRecorder(); defer { recorder.destroy() }
        let selected = UIWindow(), other = UIWindow(); recorder.setWindow(selected)
        let native = try XCTUnwrap(Mirror(reflecting: recorder).children.first { $0.label == "native" }?.value as? RelayVideoRecorder)
        let valid = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "team", relayID: "one", publishableKey: "key"))))
        let rejected = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "another-team", relayID: "two", publishableKey: "key"))))
        let disabled = try XCTUnwrap(recorder.attach(destination: RelayReplayDestination(configuration: try .init(teamID: "team", relayID: "two", publishableKey: "key", screenshotEnabled: false))))
        for attachment in [rejected, disabled, valid] {
            _ = attachment.freeze(submissionID: UUID().uuidString, isRetry: false, allowed: attachment !== valid, window: other)
            let stored = Mirror(reflecting: native).children.first { $0.label == "window" }?.value as? UIWindow
            XCTAssertTrue(stored === selected)
        }
    }
    func testOriginalLeaseDeadlineIsNotExtendedAndLateJobsAreRejected() async throws {
        let recorder = RelayVideoRecorder(); defer { recorder.destroy() }
        let attachment = try XCTUnwrap(recorder.attach(scope: "scope")), submission = UUID().uuidString
        let lease = recorder.freeze(attachmentID: attachment, submissionID: submission, isRetry: false, allowed: true)
        let expiry = try XCTUnwrap(recorder.deadline(leaseID: lease))
        XCTAssertEqual(lease, recorder.freeze(attachmentID: attachment, submissionID: submission, isRetry: true, allowed: true))
        XCTAssertEqual(recorder.deadline(leaseID: lease), expiry)
        XCTAssertNil(recorder.deadline(leaseID: lease, now: expiry.addingTimeInterval(0.001)))
        let video = RelayRecordedVideo(url: nil, omitted: "history-unavailable", width: 0, height: 0, byteSize: 0, durationMs: 0, startedBeforeEventMs: 0, endedBeforeEventMs: 0)
        let destination = RelayReplayDestination(configuration: try .init(teamID: "team", relayID: "one", publishableKey: "key", baseURL: URL(string: "http://127.0.0.1:1")!))
        do { try await ReplayUpload.send(video: video, submissionID: submission, destination: destination, deadline: .distantPast); XCTFail("Expired queued media must never start HTTP") }
        catch is CancellationError {}
    }

    func testTemporaryPruningRemovesOnlyExpiredOwnedNames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let expired = "1000-\(UUID().uuidString).mp4", live = "3000-\(UUID().uuidString).mp4"
        for name in [expired, live, "notes.txt", "1000-host-file.mp4"] { try Data([1]).write(to: directory.appendingPathComponent(name)) }
        ReplayTemporaryFiles.pruneExpired(in: directory, now: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), [live, "notes.txt", "1000-host-file.mp4"].sorted())
    }

    func testDisabledAttachmentsDoNotClaimRecorderAndUnknownRetryHasNoNewHistory() async throws {
        let recorder = RelayVideoRecorder(fps: 100) // Invalid values use automatic sampling.
        let disabled = try XCTUnwrap(recorder.attach(scope: "scope", enabled: false))
        let other = RelayVideoRecorder()
        let active = try XCTUnwrap(other.attach(scope: "other"))
        XCTAssertNil(recorder.attach(scope: "scope"))
        let lease = other.freeze(attachmentID: active, submissionID: UUID().uuidString, isRetry: true, allowed: true)
        let video = try await other.materialize(leaseID: lease)
        XCTAssertNil(video.url); XCTAssertEqual(video.omitted, "retry-history-unavailable")
        other.destroy()
        let id = try XCTUnwrap(recorder.attach(scope: "scope"))
        XCTAssertNil(recorder.attach(scope: "different"))
        let noCapture = recorder.freeze(attachmentID: id, submissionID: UUID().uuidString, isRetry: false, allowed: false)
        let disabledVideo = try await recorder.materialize(leaseID: noCapture)
        XCTAssertEqual(disabledVideo.omitted, "capture-disabled")
        recorder.detach(attachmentID: disabled); recorder.destroy()
    }
    func testFreezeRetryAndBackgroundKeepLeaseWhilePrivacyAndClearReleaseIt() async throws {
        let recorder = RelayVideoRecorder(fps: 1)
        let attachment = try XCTUnwrap(recorder.attach(scope: "scope")); let submission = UUID().uuidString
        let first = recorder.freeze(attachmentID: attachment, submissionID: submission, isRetry: false, allowed: true)
        XCTAssertEqual(first, recorder.freeze(attachmentID: attachment, submissionID: submission, isRetry: true, allowed: true))
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(first, recorder.freeze(attachmentID: attachment, submissionID: submission, isRetry: true, allowed: true))
        let prohibited = recorder.freeze(attachmentID: attachment, submissionID: submission, isRetry: true, allowed: false)
        let prohibitedVideo = try await recorder.materialize(leaseID: prohibited)
        XCTAssertEqual(prohibitedVideo.omitted, "capture-disabled")
        recorder.clear()
        let cleared = try await recorder.materialize(leaseID: first)
        XCTAssertEqual(cleared.omitted, "replay-unavailable")
        recorder.destroy()
    }
    func testOwnedCompressedRingMuxesAnMP4WithinEventAndTenSecondBounds() async throws {
        let encoder = ReplayEncoder(); defer { encoder.stop() }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 48)).image { context in UIColor.systemBlue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 32, height: 48)) }
        let cgImage = try XCTUnwrap(image.cgImage); let base = CACurrentMediaTime()
        for index in 0..<13 {
            await withCheckedContinuation { continuation in encoder.encode(image: cgImage, time: base + Double(index), fps: 1) { continuation.resume() } }
        }
        let frames = encoder.snapshot(at: base + 12.5)
        XCTAssertFalse(frames.samples.isEmpty); XCTAssertLessThanOrEqual(frames.bytes, 2 * 1024 * 1024)
        let first = try XCTUnwrap(frames.samples.first)
        let start = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(first)), end = ReplayEncoder.endTime(frames)
        XCTAssertGreaterThanOrEqual(start, frames.eventTime - 10); XCTAssertLessThanOrEqual(end, frames.eventTime)
        let url = try await Task.detached { try ReplayEncoder.mux(frames, deadline: CACurrentMediaTime() + 10) }.value
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url); XCTAssertTrue(data.range(of: Data("ftyp".utf8)) != nil)
        let duration = try await AVURLAsset(url: url).load(.duration)
        XCTAssertEqual(CMTimeGetSeconds(duration), end - start, accuracy: 0.01)
        XCTAssertLessThanOrEqual(CMTimeGetSeconds(duration), 10.001)
    }
}
