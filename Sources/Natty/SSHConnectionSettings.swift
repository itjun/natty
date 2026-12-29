import Foundation

enum SSHConnectionSettings {
    static let automaticKey = "ssh.automaticReconnect"
    static let recoveryKey = "ssh.retryOnNetworkChange"
    static let keepaliveKey = "ssh.keepalive"
    static let intervalKey = "ssh.customInterval"
    static let countKey = "ssh.customCount"
    static let timeoutKey = "ssh.retryTimeout"
    static let changed = Notification.Name("NattySSHPreferencesChanged")

    enum Mode: String, CaseIterable {
        case stable, standard, fast, custom
        var title: String {
            switch self {
            case .stable: String(localized: "Stability  30 s × 5")
            case .standard: String(localized: "Standard  30 s × 3")
            case .fast: String(localized: "Fast  15 s × 3")
            case .custom: String(localized: "Custom")
            }
        }
    }

    static var automatic: Bool { UserDefaults.standard.object(forKey: automaticKey) as? Bool ?? true }
    static var onRecovery: Bool { UserDefaults.standard.object(forKey: recoveryKey) as? Bool ?? true }

    static func keepalive(_ defaults: UserDefaults = .standard) -> (interval: Int, count: Int) {
        switch Mode(rawValue: defaults.string(forKey: keepaliveKey) ?? "") ?? .stable {
        case .stable: return (30, 5)
        case .standard: return (30, 3)
        case .fast: return (15, 3)
        case .custom:
            return (min(120, max(5, defaults.object(forKey: intervalKey) as? Int ?? 30)),
                    min(10, max(1, defaults.object(forKey: countKey) as? Int ?? 5)))
        }
    }

    /// 只为新连接补默认值。代理连接保持原握手时限。
    static func options(_ configuration: ResolvedSSHConfiguration, automatic: Bool,
                        hasExplicitKeepalive: Bool) -> [String] {
        var args = [String]()
        if !hasExplicitKeepalive && !configuration.hasCustomKeepalive {
            let value = keepalive()
            args += ["-o", "ServerAliveInterval=\(value.interval)", "-o", "ServerAliveCountMax=\(value.count)"]
        }
        if automatic && !configuration.hasTimeout && !configuration.usesProxy {
            let timeout = min(120, max(5, UserDefaults.standard.object(forKey: timeoutKey) as? Int ?? 10))
            args += ["-o", "ConnectTimeout=\(timeout)"]
        }
        return args
    }
}

enum SSHReconnectPolicy {
    static let delays: [TimeInterval] = [1, 3, 8, 15, 30, 60, 60]
    static let limit: TimeInterval = 30 * 60
    static let parallel = 3
    static let stable: TimeInterval = 5

    static func delay(after attempts: Int, age: TimeInterval, failure: SSHFailure) -> TimeInterval? {
        guard failure.canRetry, attempts >= 0 else { return nil }
        // 无可靠证据时只尝试三次，避免反复认证和错误配置循环。
        if failure == .unknown || failure == .sharedConnectionClosed || failure == .signal || failure == .helper {
            guard attempts < 3 else { return nil }
        }
        let delay = attempts < delays.count ? delays[attempts] : 300
        return age + delay <= limit ? delay : nil
    }
}
