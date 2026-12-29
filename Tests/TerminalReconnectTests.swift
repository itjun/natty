import AppKit
@testable import Natty

@main enum TerminalReconnectTests {
    @MainActor static func main() {
        policyAndFailureClassification()
        TerminalReconnectTests.sharedConnectionFailures()
        TerminalReconnectTests.diagnosticHistory()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let model = AppModel()
        model.openRemoteTerminal("reconnect-fixture", at: "/tmp", placement: .newTab, beside: UUID(), in: model.mainWindow)
        wait(until: { !model.tabs.isEmpty }, seconds: 5)
        let id = model.tabs.first!.id
        defer { model.closeTab(id) }
        model.terminalDidExit(id, code: 255, lived: 3600)
        wait(until: { model.tabs.first!.reconnectAttempts == 1 }, seconds: 2)
        model.terminalDidExit(id, code: 255, lived: 0.1)
        expect(model.tabs.first!.reconnecting, "短暂的 SSH 传输失败后仍应继续第 2 次重试")
        wait(until: { model.tabs.first!.reconnectAttempts == 2 }, seconds: 4)
        model.terminalDidExit(id, code: 255, lived: 0.1)
        wait(until: { model.tabs.first!.reconnectAttempts == 3 }, seconds: 9)
        model.networkDidRecover()
        model.terminalDidExit(id, code: 255, lived: 0.1)
        expect(model.tabs.first!.connectionNotice == .waiting(0), "网络恢复时旧尝试尚未结束，也应在失败后自动开启新一轮")
        wait(until: { model.tabs.first!.reconnectAttempts == 1 }, seconds: 2)
        model.terminalDidExit(id, code: 255, lived: 0.1)
        wait(until: { model.tabs.first!.reconnectAttempts == 2 }, seconds: 4)
        model.terminalDidExit(id, code: 255, lived: 0.1)
        wait(until: { model.tabs.first!.reconnectAttempts == 3 }, seconds: 9)
        model.terminalDidExit(id, code: 255, lived: 0.1)
        expect(model.tabs.first!.connectionNotice == .failed(3), "同一网络下三次失败后应停止，避免无限重试")
        model.refreshNetworkAfterWake()
        expect(model.tabs.first!.connectionNotice == .failed(3), "单独唤醒不能重置已耗尽的重试次数")
        let monitor = NetworkRecoveryMonitor { model.networkDidRecover() }
        let office = NetworkRecoveryMonitor.State(isAvailable: true, configuration: ["en0=office"])
        monitor.receive(office)
        run(for: 2.2)
        expect(model.tabs.first!.connectionNotice == .failed(3), "首次网络快照不应无故刷新重试额度")
        monitor.receive(.init(isAvailable: false, configuration: []))
        monitor.receive(office)
        wait(until: { model.tabs.first!.connectionNotice == .connecting(1) }, seconds: 4)
        expect(!model.tabs.first!.exited, "网络恢复后失败会话应自动启动新一轮连接")
        let generation = model.tabs.first!.generation
        model.networkDidRecover()
        expect(model.tabs.first!.generation == generation, "网络通知不能重复启动正在连接的终端")
        // 未收到远端 shell 报告前，即使进程活过五秒也不能清空失败次数。
        run(for: 5.2)
        expect(model.tabs.first!.reconnectAttempts == 1, "等待认证或连接超时不等于连接稳定")
        model.cancelReconnect(id)
        model.networkDidRecover()
        run(for: 1.2)
        expect(model.tabs.first!.connectionNotice == .disconnected, "用户取消的连接不应被网络恢复重新启动")
        model.reconnect(id)
        model.noteWorkingDirectory("/srv/recovered", forSession: model.tabs.first!.sessionID)
        model.networkDidRecover()
        expect(model.tabs.first!.connectionNotice == .recovered, "已恢复的终端不应被网络通知打断")
        expect(model.tabs.first!.remoteDirectory == "/srv/recovered", "恢复连接应保留远程工作目录")
        let session = model.tabs.first!.sessionID
        model.sshConnections.receive(.failure(.authentication, signal: nil), for: session)
        model.terminalDidExit(id, code: 255, lived: 0.1)
        model.networkDidRecover()
        expect(model.tabs.first!.connectionNotice == .requiresAttention(.authentication), "认证失败应等待人工处理")
        expect(!model.tabs.first!.canRunCommands, "断线期间不能提交命令")
        model.sshConnections.receive(.shell, for: session)
        expect(model.tabs.first!.exited, "退出后的回调不能使会话复活")
        model.reconnect(id)
        let retrySession = model.tabs.first!.sessionID
        model.noteWorkingDirectory("/old", forSession: retrySession, live: false)
        expect(model.tabs.first!.connectionNotice == .connecting(0), "回放历史目录不能确认登录")
        model.sshConnections.receive(.authentication, for: retrySession)
        expect(!model.tabs.first!.canRunCommands, "认证期间不能提交命令")
        model.sshConnections.receive(.shell, for: retrySession)
        let coordinator = model.sshConnections
        let base = NetworkRecoveryMonitor.State(isAvailable: true, configuration: ["en0"],
                                                primaryInterfaces: ["en0"], interfaces: ["en0"])
        coordinator.networkChanged(base)
        var vpn = base
        vpn.configuration.append("State:/Network/Interface/utun7/IPv4/Addresses=192.0.2.1")
        vpn.interfaces.append("utun7")
        let count = coordinator.diagnostics.entries.count
        coordinator.networkChanged(vpn)
        coordinator.networkChanged(vpn)
        let change = coordinator.diagnostics.entries.last
        expect(coordinator.diagnostics.entries.count == count + 1 && change?.event == .networkChanged &&
               change?.line.contains("+utun7") == true, "默认出口不变时也应只记录一次分流 VPN 接口新增")
        expect(model.tabs.first!.sessionID == retrySession && !model.tabs.first!.exited, "接口通知不打断健康会话")
        coordinator.networkChanged(.init(isAvailable: false, configuration: []))
        expect(!model.tabs.first!.exited && model.tabs.first!.sessionID == retrySession, "离线通知不得关闭仍在运行的 SSH")
        coordinator.receive(.failure(.timeout, signal: nil), for: retrySession)
        model.terminalDidExit(id, code: 255, lived: 0.1)
        expect(model.tabs.first!.connectionNotice == .waitingForNetwork && model.tabs.first!.retryDeadline == nil,
               "离线时不消耗重试次数")
        let pending = coordinator.pendingRetry(for: model.tabs.first!)
        expect(pending?.failure == SSHFailure.timeout.rawValue, "等待状态保存原因，不保存原命令")
        model.cancelReconnect(id)
        expect(coordinator.pendingRetry(for: model.tabs.first!) == nil, "取消后不再持久化待重试任务")
        coordinator.networkChanged(.init(isAvailable: true, configuration: ["en0"]))
        coordinator.recovered()
        expect(model.tabs.first!.connectionNotice == .disconnected, "网络恢复不能覆盖主动暂停")
        coordinator.resumeAutomatic(id)
        expect(model.tabs.first!.connectionNotice == .waiting(0), "恢复自动重连应重新排队")
        let retry = PendingSSHRetry(attempts: 2, since: Date(), deadline: Date().addingTimeInterval(5),
                                    failure: SSHFailure.timeout.rawValue)
        coordinator.restore(id, retry: retry)
        expect(model.tabs.first!.connectionNotice == .waiting(2) && model.tabs.first!.retryDeadline == retry.deadline,
               "重启后恢复倒计时和已重试次数")
        model.closeTab(id)
        model.networkDidRecover()
        run(for: 1.2)
        expect(model.tabs.isEmpty, "关闭的终端不能被待执行重试复活")
        connectionSafety()
        monitorTransitions()
        print("PASS: 三次退避重试、网络恢复、取消、关闭、稳定连接与网络事件去重")
    }

    @MainActor static func connectionSafety() {
        let model = AppModel()
        let window = model.mainWindow
        for _ in 0..<2 {
            model.openRemoteTerminal("shared-fixture", at: "/tmp", placement: .newTab, beside: UUID(), in: window)
        }
        wait(until: { model.tabs.count == 2 }, seconds: 5)
        let first = model.tabs[0], second = model.tabs[1]
        defer { model.closeTabs([first.id, second.id]) }
        let selected = window.selectedTabID
        let coordinator = model.sshConnections
        model.hostUnavailable(first.sessionID)
        model.refreshNetworkAfterWake()
        expect(model.tabs.first?.connectionNotice == .requiresAttention(.helper), "后台通信失败不能触发新登录")
        expect(window.selectedTabID == selected, "后台通信失败不能抢焦点")
        model.reconnect(first.id)
        let active = model.tabs[0]
        expect(active.launchIntent == .manualReconnect && coordinator.pendingRetry(for: active) == nil,
               "手动重连不能保存为自动重试任务")
        coordinator.receive(.authentication, for: active.sessionID)
        model.hostUnavailable(second.sessionID)
        model.reconnect(second.id)
        run(for: 0.7)
        expect(model.tabs[1].reconnecting, "等待认证时应继续占用同一主机名额")
        coordinator.receive(.shell, for: active.sessionID)
        wait(until: { !model.tabs[1].exited }, seconds: 2)
        model.cancelReconnect(second.id)
        model.refreshNetworkAfterWake()
        expect(model.tabs[1].connectionNotice == .disconnected, "唤醒不能覆盖用户取消")
        model.openLocalTerminal(at: "/tmp", placement: .newTab, beside: first.id, in: window)
        wait(until: { model.tabs.count == 3 }, seconds: 5)
        let local = model.tabs.first { $0.isLocal }!
        defer { model.closeTab(local.id) }
        let order = model.sidebarOrder(in: window)
        let focus = window.selectedTabID
        model.hostUnavailable(local.sessionID)
        expect(model.tab(forSession: local.sessionID)?.exited == true, "接回失败应保留原本地标签")
        expect(model.sidebarOrder(in: window) == order && window.selectedTabID == focus, "接回失败不能改变布局和焦点")
    }

    static func policyAndFailureClassification() {
        let custom = ResolvedSSHConfiguration(hostName: "fixture", user: "user", port: "22", hasRemoteCommand: true)
        let plain = ResolvedSSHConfiguration(hostName: "fixture", user: "user", port: "22")
        expect(TerminalLaunchIntent.new.loginOptions(for: custom) == .success([]), "主动新建保留登录配置")
        expect(TerminalLaunchIntent.attachOnly.loginOptions(for: plain) == .failure(.helper), "接回不能降级为新连接")
        for intent in [TerminalLaunchIntent.restore, .automaticRetry, .manualReconnect] {
            expect(intent.loginOptions(for: nil) == .failure(.configuration), "无法确认配置时不能再次执行登录命令")
            let options = try? intent.loginOptions(for: plain).get()
            expect(options?.contains("RemoteCommand=none") == true && options?.contains("PermitLocalCommand=no") == true,
                   "恢复和重连均禁用登录附带命令")
        }
        for intent in [TerminalLaunchIntent.restore, .automaticRetry] {
            expect(intent.loginOptions(for: custom) == .failure(.remoteCommand), "不能自动重放自定义远程命令")
        }
        let unknown = SSHFailureClassifier().interruption(code: 255, elapsed: 0.2)
        expect(!unknown.canRetry, "未能识别的快速登录失败不能重复认证")
        var early = SSHFailureClassifier()
        early.receive(Data("Host key verification failed.\r\n".utf8), shell: false)
        expect(early.interruption(code: 255, elapsed: 0.1) == .hostKey, "握手之前的密钥错误应暂停")
        let delays = (0...7).compactMap { SSHReconnectPolicy.delay(after: $0, age: 0, failure: .timeout) }
        expect(delays == [1, 3, 8, 15, 30, 60, 60, 300], "网络故障应先快速重试再降低频率")
        expect(SSHReconnectPolicy.delay(after: 8, age: 1700, failure: .reset) == nil, "不能跨越本轮重试上限")
        for cause in [SSHFailure.unknown, .sharedConnectionClosed, .signal, .helper] {
            expect(SSHReconnectPolicy.delay(after: 3, age: 60, failure: cause) == nil, "无明确网络证据时限制重试次数")
        }
        for cause in [SSHFailure.authentication, .hostKey, .configuration, .remoteCommand] {
            expect(SSHReconnectPolicy.delay(after: 0, age: 0, failure: cause) == nil, "不能自动重放不安全的连接")
            let state = SSHConnectionState.requiresAttention(cause)
            expect(SSHConnectionState(pausedReason: state.pausedReason!) == state, "重启后保留人工处理状态")
        }
        var parser = SSHFailureClassifier()
        parser.receive(Data("host's pass".utf8), shell: false)
        parser.receive(Data("word: ".utf8), shell: false)
        expect(parser.isPrompt, "认证提示可能分多次到达")
        parser.receive(Data("\r\nfixture: Permission denied (publickey).\r\nConnection closed by remote host\r\n".utf8), shell: false)
        expect(parser.failure == .authentication, "保留关闭提示前的认证错误")
        parser.receive(Data("fixture: Permission denied (publickey).\r\n".utf8), shell: true)
        expect(parser.failure == nil && !parser.isPrompt, "登录后的普通输出不是 SSH 认证错误")
        parser.receive(Data("client_loop: send disconnect: Bro".utf8), shell: true)
        parser.receive(Data("ken pipe\r\n".utf8), shell: false)
        expect(parser.failure == .reset, "SSH 传输错误支持分片")
        let config = Data("hostname 192.0.2.1\nuser user\nport 22\nproxyjump gateway\nremotecommand custom\nconnecttimeout 17\nserveraliveinterval 40\n".utf8)
        guard let resolved = try? ResolvedSSHConfiguration.parse(config) else { fatalError("配置解析失败") }
        expect(resolved.hasRemoteCommand && SSHNetworkPath.address(for: resolved) == nil, "跳板机目标不直接探测")
        expect(SSHConnectionSettings.options(resolved, automatic: true, hasExplicitKeepalive: false).isEmpty,
               "用户已有超时和保活配置不能被覆盖")
    }

    static func sharedConnectionFailures() {
        var parser = SSHFailureClassifier()
        parser.receive(Data("\u{1B}[32m$ \u{1B}[0mShared con".utf8), shell: true)
        parser.receive(Data("nection to 2001:db8::1 closed.\r\n".utf8), shell: false)
        expect(parser.interruption(code: 255, elapsed: 3600) == .sharedConnectionClosed,
               "彩色提示符后分段到达的共享连接关闭应单独识别")
        expect(parser.interruption(code: nil, elapsed: 3600) == .signal, "共享连接提示不覆盖进程信号")
        parser.receive(Data("mux_client_request_session: read from master failed: Broken pipe\r\n".utf8), shell: true)
        expect(parser.failure == .sharedConnectionClosed, "识别 OpenSSH 复用通道读取失败")
        parser.receive(Data("example: Shared connection to demo closed.\r\n".utf8), shell: true)
        expect(parser.failure == nil, "普通输出中引用的关闭文本不算故障")
        parser.receive(Data("Timeout, server demo not responding.\r\nShared connection to demo closed.\r\n".utf8), shell: true)
        expect(parser.failure == .timeout, "保留共享连接关闭前明确的超时证据")
        var login = SSHFailureClassifier()
        login.receive(Data("Shared connection to demo closed.\r\n".utf8), shell: false)
        let early = login.interruption(code: 255, elapsed: 0.1)
        expect(early.isSharedConnectionClosed && !early.canRetry, "识别快速退出的共享连接，保留登录失败保护")
        login.receive(Data("Host key verification failed.\r\nShared connection to demo closed.\r\n".utf8), shell: false)
        expect(login.failure == .hostKey, "共享连接关闭不能掩盖主机密钥异常")
    }

    @MainActor static func diagnosticHistory() {
        let suite = "Natty.SSHDiagnostics." + UUID().uuidString
        let storage = UserDefaults(suiteName: suite)!
        defer { storage.removePersistentDomain(forName: suite) }
        let tab = UUID()
        let old = #"[{"id":"\#(UUID())","tab":"\#(tab)","time":\#(Date().timeIntervalSinceReferenceDate),"event":"started"}]"#
        storage.set(Data(old.utf8), forKey: "ssh.connectionHistory")
        let log = SSHConnectionDiagnostics(storage: storage)
        expect(log.entries.first?.event == .started && log.entries.first?.path == nil, "旧诊断没有路径字段也应保留")
        log.recordRoute(tab, .direct("en0"), previous: nil)
        log.recordRoute(tab, .direct("en0"), previous: .direct("en0"))
        log.recordRoute(tab, .tunnel("utun7"), previous: .direct("en0"))
        expect(log.entries.map(\.event) == [.started, .routeObserved, .routeChanged], "首次路由、重复通知与切换应区分")
        expect(log.entries.last?.line.contains("en0 → VPN utun7") == true, "诊断显示目标路由切换前后的接口")
        let network = NetworkRecoveryMonitor.State(isAvailable: true, configuration: ["Router=192.0.2.1"],
                                                  primaryInterfaces: ["en0"], interfaces: ["en0", "alice@demo"])
        log.record(tab, .networkChanged, path: .init(network: network), previousPath: .offline)
        log.recordRoute(tab, .direct("alice@demo"), previous: .tunnel("utun7"))
        log.record(tab, .interrupted, failure: .sharedConnectionClosed, exit: 255, path: .init(route: .tunnel("utun7")))
        log.save()
        let saved = String(decoding: storage.data(forKey: "ssh.connectionHistory")!, as: UTF8.self)
        let restored = SSHConnectionDiagnostics(storage: storage)
        let copied = restored.entries.map(\.line).joined(separator: "\n")
        expect(restored.entries.count == log.entries.count && restored.entries.last?.failure == .sharedConnectionClosed &&
               copied.contains("en0 → VPN utun7"), "诊断保存后仍能复制故障类型与路由变化")
        for field in ["192.0.2.1", "alice@demo", "Router="] {
            expect(!saved.contains(field) && !copied.contains(field), "网络配置和非接口文本不得写入或复制")
        }
    }

    @MainActor static func monitorTransitions() {
        var recoveries = 0
        var routeChanges = 0
        let monitor = NetworkRecoveryMonitor { recoveries += 1 }
        monitor.onRouteChange = { routeChanges += 1 }
        let home = NetworkRecoveryMonitor.State(isAvailable: true, configuration: ["utun5", "en0=home"])
        let office = NetworkRecoveryMonitor.State(isAvailable: true, configuration: ["utun5", "en0=office"])
        monitor.receive(home)
        monitor.receiveRouteChange()
        monitor.receive(office)
        monitor.receiveRouteChange()
        monitor.receive(office)
        wait(until: { recoveries == 1 }, seconds: 3)
        expect(routeChanges == 0, "接口恢复时已统一检查路由，不再额外触发诊断查询")
        monitor.receive(office)
        monitor.receiveRouteChange()
        monitor.receiveRouteChange()
        run(for: 2.2)
        expect(routeChanges == 1, "单独推送的路由变化合并后只刷新一次诊断")
        expect(recoveries == 1, "相同网络重复通知不能重复恢复")
        monitor.receive(home)
        monitor.receive(.init(isAvailable: false, configuration: []))
        monitor.receiveRouteChange()
        run(for: 2.2)
        expect(recoveries == 1 && routeChanges == 1, "网络再次断开应取消待执行的恢复和路由刷新")
        monitor.receive(office)
        wait(until: { recoveries == 2 }, seconds: 3)
        var transient: NetworkRecoveryMonitor? = NetworkRecoveryMonitor { recoveries += 100 }
        transient?.receive(home)
        transient?.receive(office)
        transient = nil
        run(for: 2.2)
        expect(recoveries == 2, "释放监听器应取消待执行的恢复")
    }

    @MainActor static func run(for seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor static func wait(until condition: () -> Bool, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        expect(condition(), "等待状态变化超时")
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
}
