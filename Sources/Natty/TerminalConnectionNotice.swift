import Foundation

/// UI 与调度器使用同一套状态。等待重试的时间和次数由 PendingSSHRetry 保存。
enum SSHConnectionState: Equatable {
    case connecting(Int), reattaching, authenticating, verifying, interactive, connected, degraded
    case waitingForNetwork, waitingForVPN, waiting(Int), recovered
    case disconnected, failed(Int), requiresAttention(SSHFailure)

    var isWaiting: Bool {
        switch self {
        case .waiting, .waitingForNetwork, .waitingForVPN: true
        default: false
        }
    }

    var isStarting: Bool {
        switch self {
        case .connecting, .authenticating, .verifying: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .waitingForNetwork: String(localized: "Waiting for network")
        case .waitingForVPN: String(localized: "Waiting for VPN")
        case .waiting: String(localized: "Waiting to reconnect")
        case .connecting(let n): n == 0 ? String(localized: "Connecting…") : String(localized: "Reconnecting…")
        case .reattaching: String(localized: "Reattaching to terminal…")
        case .authenticating: String(localized: "Waiting for authentication")
        case .verifying: String(localized: "Checking SSH connection…")
        case .interactive: String(localized: "Shell status unknown")
        case .connected: String(localized: "Connected")
        case .degraded: String(localized: "Network interrupted")
        case .recovered: String(localized: "Reconnected")
        case .disconnected: String(localized: "Automatic reconnect paused")
        case .failed: String(localized: "Connection closed")
        case .requiresAttention(let failure): failure.title
        }
    }

    var sidebarTitle: String? {
        switch self {
        case .interactive, .connected: nil
        default: title
        }
    }
}

enum SSHSessionEvent {
    case starting(reattaching: Bool)
    case configured(ResolvedSSHConfiguration)
    case ready(reattached: Bool)
    case authentication, authenticationEnded
    case shell
    case failure(SSHFailure, signal: Int32?)
}
extension SSHConnectionState {
    var pausedReason: String? {
        switch self {
        case .disconnected: "cancelled"
        case .failed(let count): "stopped-\(count)"
        case .requiresAttention(let issue): issue.rawValue
        default: nil
        }
    }

    init?(pausedReason: String) {
        if pausedReason == "cancelled" { self = .disconnected }
        else if pausedReason.hasPrefix("stopped-"), let count = Int(pausedReason.dropFirst(8)), count >= 0 {
            self = .failed(count)
        }
        else if let issue = SSHFailure(rawValue: pausedReason), !issue.canRetry || issue == .helper { self = .requiresAttention(issue) }
        else { return nil }
    }
}
