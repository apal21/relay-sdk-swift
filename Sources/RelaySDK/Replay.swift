import UIKit

/// Implemented by the optional RelayReplay product; the base SDK never records video.
@MainActor public protocol RelayReplayProvider: AnyObject {
    func attach(destination: RelayReplayDestination) -> (any RelayReplayAttachment)?
}

@MainActor public protocol RelayReplayAttachment: AnyObject {
    func freeze(submissionID: String, isRetry: Bool, allowed: Bool, window: UIWindow?) -> any RelayReplayLease
    func detach()
}

@MainActor public protocol RelayReplayLease: AnyObject {
    /// Called only after durable event acceptance; must return without waiting for media.
    func accepted()
    /// Discard explicitly cancelled work; an ordinary delivery failure keeps its original lease.
    func cancel()
}

public struct RelayReplayDestination: Sendable {
    public let configuration: RelayConfiguration
    public var scope: String {
        let app = configuration.appID ?? Bundle.main.bundleIdentifier ?? "unknown"
        let base = configuration.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return [base, configuration.teamID, app].map { "\($0.utf8.count):\($0)" }.joined()
    }
    init(configuration: RelayConfiguration) { self.configuration = configuration }
}
