import Foundation

/// What to do when a shell-integrated command exits. The engine only reports the exit; the host
/// decides whether to notify or ring the bell.
struct CommandFinishedPolicy: Equatable {
    enum Mode: String {
        case never
        case unfocused
        case always
    }

    /// 成功或状态未知时，仅提醒后台长任务；失败通知不受耗时和前后台限制。
    static let fallbackThreshold: TimeInterval = 10

    static let fallback = CommandFinishedPolicy(
        mode: .unfocused,
        notify: true,
        bell: false,
        threshold: CommandFinishedPolicy.fallbackThreshold
    )

    var mode: Mode
    var notify: Bool
    var bell: Bool
    var threshold: TimeInterval

    /// `attended`: the app is frontmost and the session is on screen.
    func actions(exitCode: Int?, duration: TimeInterval, attended: Bool) -> (notify: Bool, bell: Bool) {
        let isFailure = exitCode.map { $0 != 0 } ?? false
        if mode == .never {
            return (isFailure, false)
        }
        if mode == .unfocused && attended {
            return (isFailure, false)
        }
        if duration < threshold {
            return (isFailure, false)
        }
        return (isFailure || notify, bell)
    }
}
