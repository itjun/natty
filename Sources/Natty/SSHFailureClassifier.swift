import Foundation

enum SSHFailure: String, Codable, Error {
    case offline, route, timeout, reset, refused, dns, authentication, hostKey, configuration, remoteCommand, helper, signal, unknown, unverifiedLogin
    var canRetry: Bool {
        switch self {
        case .authentication, .hostKey, .configuration, .remoteCommand, .unverifiedLogin: false
        default: true
        }
    }
    var title: String {
        switch self {
        case .offline: String(localized: "Network unavailable")
        case .route: String(localized: "No route to host")
        case .timeout: String(localized: "SSH timeout")
        case .reset: String(localized: "SSH connection interrupted")
        case .refused: String(localized: "Connection refused")
        case .dns: String(localized: "Host lookup failed")
        case .authentication: String(localized: "Authentication failed")
        case .hostKey: String(localized: "Check the host key")
        case .configuration: String(localized: "Check SSH configuration")
        case .remoteCommand: String(localized: "Remote command requires manual reconnect")
        case .helper: String(localized: "Terminal host unavailable")
        case .signal: String(localized: "SSH process interrupted")
        case .unknown, .unverifiedLogin: String(localized: "Unknown SSH error")
        }
    }
}

/// 只解析当前进程的实时输出。行片段限定在内存中，绝不作为诊断内容保存。
struct SSHFailureClassifier {
    private var tail = Data()
    private(set) var isPrompt = false
    private(set) var hasShell = false

    // 只在退出时解析末尾消息，正常输出不做逐行解码、正则或日志写入。
    var failure: SSHFailure? {
        let lines = String(decoding: tail, as: UTF8.self).lowercased().split(whereSeparator: \.isNewline)
        guard let line = lines.last else { return nil }
        let reason = Self.classify(String(line), duringLogin: !hasShell)
        if reason?.canRetry == false { return reason }
        // OpenSSH 可能在认证失败或密钥告警后补一行关闭提示。
        if !hasShell {
            for line in lines.dropLast().suffix(4).reversed() {
                if let issue = Self.classify(String(line), duringLogin: true), !issue.canRetry { return issue }
            }
        }
        return reason
    }

    func interruption(code: Int32?, elapsed: TimeInterval) -> SSHFailure {
        if let failure { return failure }
        if isPrompt { return .authentication }
        // 可能是旧版托管进程漏掉了登录报错。没有传输故障证据时不重复认证。
        if code == 255 && !hasShell && elapsed < 12 { return .unverifiedLogin }
        return code == nil ? .signal : .unknown
    }

    mutating func receive(_ data: Data, shell: Bool) {
        if shell && !hasShell {
            hasShell = true
            isPrompt = false
            tail.removeAll()
        }
        if data.count >= 2048 { tail = Data(data.suffix(2048)) }
        else {
            let excess = tail.count + data.count - 2048
            if excess > 0 { tail.removeFirst(excess) }
            tail.append(data)
        }
        guard !hasShell, !data.isEmpty else { return }
        if data.last == 10 || data.last == 13 { isPrompt = false; return }
        let prompt = String(decoding: tail.suffix(256), as: UTF8.self)
            .split(whereSeparator: \.isNewline).last?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        isPrompt = prompt.hasSuffix("password:") || prompt.hasSuffix("verification code:")
            || prompt.hasPrefix("enter passphrase for key ") || prompt.contains("are you sure you want to continue connecting")
    }

    static func classify(_ text: String, duringLogin: Bool) -> SSHFailure? {
        if duringLogin {
            if text.contains("host key verification failed") || text.contains("remote host identification has changed!")
                || text.contains("host key is known for") { return .hostKey }
            if text.contains(": permission denied (") || text.hasPrefix("permission denied (")
                || text.contains("too many authentication failures") || text.hasPrefix("permission denied, please try again")
                || text.contains("no supported authentication methods available") { return .authentication }
            if text.contains("bad configuration option")
                || text.hasPrefix("bad owner or permissions on ") || text.hasPrefix("cannot execute command-line and remote command") {
                return .configuration
            }
            if text.hasPrefix("ssh: could not resolve hostname ") { return .dns }
        }
        guard text.hasPrefix("ssh: ") || text.hasPrefix("client_loop: ") || text.hasPrefix("connection ")
            || text.hasPrefix("read from remote host ") || text.hasPrefix("ssh_dispatch_run_fatal:")
            || text.hasPrefix("timeout, server ") || text.hasPrefix("kex_exchange_identification:")
            || text.hasPrefix("packet_write_wait:") || text.hasPrefix("write failed:") else { return nil }
        if text.contains("timed out") || text.contains("timeout during") || text.contains("not responding") { return .timeout }
        if text.contains("no route to host") { return .route }
        if text.contains("network is unreachable") { return .offline }
        if text.contains("connection refused") { return .refused }
        if text.contains("broken pipe") || text.contains("reset by peer") || text.contains("connection reset")
            || text.contains("closed by") || text.hasSuffix(" closed.") { return .reset }
        return nil
    }
}
