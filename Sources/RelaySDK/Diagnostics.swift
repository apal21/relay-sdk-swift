import UIKit
import Network
import os

@MainActor
enum Diagnostics {
    static func snapshot(window: UIWindow? = nil, hostView: UIView? = nil) -> [String: JSONValue] {
        let device = UIDevice.current
        let process = ProcessInfo.processInfo
        let view = hostView ?? window
        let traits = view?.traitCollection ?? UITraitCollection.current
        let maximumJSONInteger: Double = 9_007_199_254_740_991
        var result: [String: JSONValue] = [
            "osName": .string(device.systemName), "osVersion": .string(device.systemVersion),
            "model": .string(device.model), "manufacturer": .string("Apple"),
            "language": .string(Locale.preferredLanguages.first ?? Locale.current.identifier)
        ]
        if let window {
            let bounds = window.bounds
            let scale = window.screen.scale
            if bounds.width.isFinite, bounds.height.isFinite, scale.isFinite,
               bounds.width >= 0, bounds.height >= 0, scale > 0 {
                result["viewport"] = .object(["width": .number(Double(bounds.width)),
                                  "height": .number(Double(bounds.height)),
                                  "scale": .number(Double(scale)),
                                  "orientation": .string(bounds.width > bounds.height ? "landscape" : "portrait")])
            }
        }
        var numbers: [(String, Double)] = [
            ("memoryTotalBytes", Double(process.physicalMemory)),
            ("processorCount", Double(process.activeProcessorCount))
        ]
        if let screen = window?.screen {
            numbers += [("displayWidthPixels", Double(screen.nativeBounds.width)), ("displayHeightPixels", Double(screen.nativeBounds.height)), ("displayMaxFramesPerSecond", Double(screen.maximumFramesPerSecond))]
        }
        for (key, value) in numbers where value.isFinite && value > 0 && value <= maximumJSONInteger && value.rounded(.towardZero) == value {
            result[key] = .number(value)
        }
        // This is app allocation headroom, not device-wide free RAM. Zero is valid.
        let available = Double(os_proc_available_memory())
        if available <= maximumJSONInteger { result["memoryAvailableAppBytes"] = .number(available) }
        result["lowPowerMode"] = .bool(process.isLowPowerModeEnabled)
        switch process.thermalState {
        case .nominal: result["thermalState"] = .string("nominal")
        case .fair: result["thermalState"] = .string("fair")
        case .serious: result["thermalState"] = .string("serious")
        case .critical: result["thermalState"] = .string("critical")
        @unknown default: break
        }
        switch traits.userInterfaceStyle {
        case .light: result["appearance"] = .string("light")
        case .dark: result["appearance"] = .string("dark")
        default: break
        }
        switch view?.effectiveUserInterfaceLayoutDirection {
        case .leftToRight: result["layoutDirection"] = .string("ltr")
        case .rightToLeft: result["layoutDirection"] = .string("rtl")
        case nil: break
        @unknown default: break
        }
        let category = traits.preferredContentSizeCategory
        if category != .unspecified, !category.rawValue.isEmpty {
            result["contentSizeCategory"] = .string(category.rawValue)
        }
        if let insets = view?.safeAreaInsets, [insets.top, insets.right, insets.bottom, insets.left].allSatisfy({ $0.isFinite && $0 >= 0 && Double($0) <= maximumJSONInteger }) {
            result["safeAreaInsets"] = .object(["top": .number(Double(insets.top)), "right": .number(Double(insets.right)),
                                                "bottom": .number(Double(insets.bottom)), "left": .number(Double(insets.left))])
        }
        let locale = Locale.current.identifier
        if !locale.isEmpty { result["locale"] = .string(locale) }
        let wasMonitoring = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        defer { device.isBatteryMonitoringEnabled = wasMonitoring }
        if device.batteryLevel >= 0, device.batteryLevel <= 1 {
            result["batteryLevel"] = .number(Double(device.batteryLevel))
            let state: String
            switch device.batteryState {
            case .charging: state = "charging"
            case .full: state = "full"
            case .unplugged: state = "unplugged"
            default: state = "unknown"
            }
            result["batteryState"] = .string(state)
        }
        return result
    }

    static func networkSnapshot() async -> [String: JSONValue]? {
        let probe = NetworkProbe()
        return await withTaskCancellationHandler(operation: { await probe.run() }, onCancel: { probe.cancel() })
    }
}

/// Owns one short-lived path monitor; the lock gates the timeout, cancellation and path callbacks.
final class NetworkProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let monitor = NWPathMonitor()
    private var continuation: CheckedContinuation<[String: JSONValue]?, Never>?
    private var finished = false
    private let queue = DispatchQueue(label: "RelaySDK.network-snapshot")

    func run() async -> [String: JSONValue]? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finished { lock.unlock(); continuation.resume(returning: nil); return }
            self.continuation = continuation
            monitor.pathUpdateHandler = { [weak self] path in
                guard path.status == .satisfied else {
                    self?.finish(path.status == .unsatisfied ? ["networkType": .string("none")] : nil)
                    return
                }
                let type: String
                if path.usesInterfaceType(.wifi) { type = "wifi" }
                else if path.usesInterfaceType(.cellular) { type = "cellular" }
                else if path.usesInterfaceType(.wiredEthernet) { type = "ethernet" }
                else { type = "other" }
                self?.finish(["networkType": .string(type), "networkExpensive": .bool(path.isExpensive),
                              "networkConstrained": .bool(path.isConstrained), "networkSupportsIPv4": .bool(path.supportsIPv4),
                              "networkSupportsIPv6": .bool(path.supportsIPv6), "networkSupportsDNS": .bool(path.supportsDNS)])
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.finish(nil) }
            lock.unlock()
        }
    }

    func cancel() { finish(nil) }

    private func finish(_ value: [String: JSONValue]?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        monitor.pathUpdateHandler = nil
        monitor.cancel()
        continuation?.resume(returning: value)
    }
}
