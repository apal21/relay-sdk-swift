import UIKit

@MainActor
enum ScreenshotCapture {
    /// UIKit rendering is synchronous and cannot be preempted. Discard work exceeding the
    /// five-second deadline and cap resolution to avoid large full-resolution allocations.
    static func capture(window: UIWindow, deadline: Date) -> RelayScreenshot? {
        let bounds = window.bounds
        let screenScale = window.screen.scale
        guard Date() < deadline, bounds.width > 0, bounds.height > 0, bounds.width.isFinite, bounds.height.isFinite,
              bounds.origin.x.isFinite, bounds.origin.y.isFinite, screenScale.isFinite, screenScale > 0 else { return nil }
        let maxEdge: CGFloat = 1440
        let scale = min(screenScale, maxEdge / max(bounds.width, bounds.height))
        guard scale.isFinite, scale > 0, bounds.width * scale > 0, bounds.height * scale > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        var rendered = false
        let image = UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            rendered = window.drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        guard rendered, Date() < deadline, let data = image.pngData(), Date() < deadline,
              data.count <= 8 * 1024 * 1024, let cgImage = image.cgImage else { return nil }
        return RelayScreenshot(data: data, width: cgImage.width, height: cgImage.height)
    }
}
