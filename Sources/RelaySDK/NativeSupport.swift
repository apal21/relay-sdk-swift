import UIKit

struct RelayScreenshot: Sendable {
    let data: Data
    let mimeType = "image/png"
    let width: Int
    let height: Int
    var byteSize: Int { data.count }
}

/// Shared with the thin React Native adapter; no configuration, transport or UI dependency.
@MainActor
enum RelayNativeSupport {
    static func snapshot(window: UIWindow?, appID: String? = nil, appVersion: String? = nil, appBuild: String? = nil) -> JSONValue {
        var app: [String: JSONValue] = ["id": .string(appID ?? Bundle.main.bundleIdentifier ?? "unknown")]
        if let version = appVersion ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String { app["version"] = .string(version) }
        if let build = appBuild ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String { app["build"] = .string(build) }
        return .object(["app": .object(app), "device": .object(Diagnostics.snapshot(window: window))])
    }

    static func capture(window: UIWindow, deadline: Date) -> RelayScreenshot? {
        guard !window.isHidden, window.windowScene?.activationState == .foregroundActive else { return nil }
        return ScreenshotCapture.capture(window: window, deadline: deadline)
    }
}
