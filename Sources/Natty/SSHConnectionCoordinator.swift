import AppKit

/// 只持久化调度信息，不存用户名、命令或启动参数。
struct PendingSSHRetry: Codable {
    let attempts: Int
    let since: Date
    let deadline: Date?
    let failure: String
}

/// AppModel 持有一个调度器。只有确认退出的 SSH 会话能进队，网络回调不操作活进程。
@MainActor
final class SSHConnectionCoordinator {
    private final class Entry {
        var address: String?
        var hostName: String?
        // 路由通知只更新诊断。调度仍依据连接启动、网络恢复和唤醒时的检查。
        var observedRoute: SSHNetworkPath.Route?
        var route = SSHNetworkPath.Route.unknown
        var usedTunnel = false
        var isCustomCommand = false
        var isManual = false
        var isInFlight = false
        var recoveryPending = false
        var isPausedBySettings = false
        var failure = SSHFailure.unknown
        var signal: Int32?
        var since: Date?
        var due: Date?
        var revision = UUID()
        var stability: Task<Void, Never>?
        var verification: Task<Void, Never>?
        var routeCheck: Task<Void, Never>?
        func cancelRouteCheck() {
            routeCheck?.cancel()
            routeCheck = nil
        }
        func invalidate() {
            revision = UUID()
            stability?.cancel()
            verification?.cancel()
            cancelRouteCheck()
            due = nil
            isInFlight = false
        }
        var lacksRoute: Bool {
            if route == .unreachable { return true }
            return usedTunnel && !route.isTunnel
        }
    }

    private weak var model: AppModel?
    private var entries = [UUID: Entry]()
    private var timer: Task<Void, Never>?
    private var announcement: Task<Void, Never>?
    private var changed = Set<UUID>()
    private var network: NetworkRecoveryMonitor.State?
    private var settling = false
    private var networkRevision = UUID()
    private var nextStart = Date.distantPast
    private var pendingRecovery = Set<UUID>()
    private var settingsObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    let diagnostics = SSHConnectionDiagnostics()

    init(model: AppModel) {
        self.model = model
        settingsObserver = NotificationCenter.default.addObserver(forName: SSHConnectionSettings.changed,
                                                                  object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.preferencesChanged() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.model?.refreshNetworkAfterWake() }
        }
    }

    deinit {
        timer?.cancel()
        announcement?.cancel()
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    private func entry(_ id: UUID) -> Entry {
        if let existing = entries[id] { return existing }
        let item = Entry()
        entries[id] = item
        return item
    }

    func route(for id: UUID) -> SSHNetworkPath.Route { entries[id]?.observedRoute ?? .unknown }

    private func recordRoute(_ route: SSHNetworkPath.Route, for id: UUID, item: Entry) {
        let previous = item.observedRoute
        item.observedRoute = route
        diagnostics.recordRoute(id, route, previous: previous)
    }

    private func diagnosticPath(for item: Entry) -> SSHDiagnostic.Path? {
        if network?.isAvailable == false { return .offline }
        if !settling, let route = item.observedRoute, route != .unknown { return SSHDiagnostic.Path(route: route) }
        return network.map { SSHDiagnostic.Path(network: $0) }
    }

    func requiresVPN(_ id: UUID) -> Bool { entries[id]?.usedTunnel == true }

    func restoreRoute(_ id: UUID, alias: String, requiresVPN: Bool) {
        let item = entry(id)
        item.usedTunnel = requiresVPN
        // 接回不能调用 ssh -G，避免触发 Match exec。只用本地已有的主机信息。
        let name = model?.host(alias)?.hostName ?? alias
        item.hostName = name
        item.address = SSHNetworkPath.numericAddress(name)
        refreshRoute(id)
    }

    func hostUnavailable(_ id: UUID) {
        let item = entry(id)
        item.invalidate()
        item.isManual = false
        item.failure = .helper
        model?.setSSH(id, .requiresAttention(.helper))
        diagnostics.record(id, .paused, failure: .helper, path: diagnosticPath(for: item))
        pump()
    }

    func pendingRetry(for tab: TerminalTab) -> PendingSSHRetry? {
        guard let item = entries[tab.id], let since = item.since,
              !item.isManual, tab.reconnecting else { return nil }
        return PendingSSHRetry(attempts: tab.reconnectAttempts, since: since, deadline: tab.retryDeadline,
                               failure: item.failure.rawValue)
    }

    func restore(_ id: UUID, retry: PendingSSHRetry) {
        guard let model, model.tabs.contains(where: { $0.id == id && $0.reconnecting }) else { return }
        let item = entry(id)
        item.since = min(retry.since, Date())
        guard let failure = SSHFailure(rawValue: retry.failure), failure != .helper else {
            hostUnavailable(id)
            return
        }
        item.failure = failure
        let attempts = max(0, retry.attempts)
        schedule(id, attempts: attempts, savedDeadline: retry.deadline)
        pump()
    }

    func remove(_ id: UUID) {
        entries.removeValue(forKey: id)?.invalidate()
        pendingRecovery.remove(id)
        changed.remove(id)
        pump()
    }

    func receive(_ event: SSHSessionEvent, for session: String) {
        guard let model, !model.isQuitting, let tab = model.tab(forSession: session), !tab.isLocal else { return }
        let id = tab.id, item = entry(id)
        guard !tab.exited else { return }
        switch event {
        case .starting(let attaching):
            item.signal = nil
            item.failure = .unknown
            if attaching {
                item.verification?.cancel()
                model.setSSH(id, .reattaching)
            } else if tab.connectionNotice == nil { model.setSSH(id, .connecting(0)) }
            diagnostics.record(id, .started, attempt: tab.reconnectAttempts, path: diagnosticPath(for: item))
        case .configured(let config):
            item.isCustomCommand = config.hasRemoteCommand
            item.hostName = config.hostName
            let address = SSHNetworkPath.address(for: config)
            if address != item.address {
                item.cancelRouteCheck()
                item.route = .unknown
                item.observedRoute = nil
                item.address = address
            }
            if tab.launchIntent == .new || tab.launchIntent == .manualReconnect { refreshRoute(id) }
        case .ready(let attached):
            if attached {
                diagnostics.record(id, .attached, path: diagnosticPath(for: item))
                if tab.connectionNotice == .reattaching || tab.connectionNotice == .connecting(tab.reconnectAttempts) {
                    model.setSSH(id, .interactive)
                }
                pump()
                return
            }
            guard tab.connectionNotice?.isStarting == true, tab.connectionNotice != .authenticating else { return }
            model.setSSH(id, .verifying)
            // 无 Shell 集成时保留人工交互，不把 helper 握手当作认证成功。
            let revision = item.revision
            item.verification?.cancel()
            item.verification = Task { [weak self, weak item] in
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, let item, item.revision == revision,
                      let model = self.model, !model.isQuitting,
                      model.tab(forSession: session)?.connectionNotice == .verifying else { return }
                // 允许人工交互，但超时不能证明已登录，不能释放连接名额。
                model.setSSH(id, .interactive)
            }
        case .authentication:
            guard !tab.exited, tab.connectionNotice?.isStarting == true || tab.connectionNotice == .interactive || tab.connectionNotice == .reattaching else { return }
            model.setSSH(id, .authenticating)
        case .authenticationEnded:
            guard tab.connectionNotice == .authenticating else { return }
            model.setSSH(id, .verifying)
            receive(.ready(reattached: false), for: session)
        case .shell:
            confirmed(tab)
        case .failure(let cause, let signal):
            item.failure = cause
            item.signal = signal
        }
    }

    /// SSH 配置和命令通道准备可能跨过一次断网。启动前按最新路由再判断一次。
    func permitsLaunch(_ session: String) async -> Bool {
        guard let model, !model.isQuitting, let tab = model.tab(forSession: session), !tab.exited else { return false }
        let isAutomatic = tab.launchIntent == .automaticRetry
        guard isAutomatic || tab.launchIntent == .restore else { return tab.launchIntent != .attachOnly }
        let item = entry(tab.id)
        let revision = item.revision
        let pathRevision = networkRevision
        item.cancelRouteCheck()
        if let address = item.address {
            let route = await SSHNetworkPath.lookup(address)
            guard !Task.isCancelled, entries[tab.id] === item, item.revision == revision,
                  !model.isQuitting, model.tab(forSession: session)?.exited == false else { return false }
            if networkRevision == pathRevision {
                item.route = route
                recordRoute(route, for: tab.id, item: item)
                if route.isTunnel && !item.usedTunnel {
                    item.usedTunnel = true
                    model.persistSession()
                }
            }
        }
        let isBlocked = settling || network?.isAvailable == false || networkRevision != pathRevision || item.lacksRoute
        guard isBlocked || (isAutomatic && !SSHConnectionSettings.automatic) else { return true }
        item.invalidate()
        item.failure = item.lacksRoute ? .route : .offline
        if item.since == nil { item.since = Date() }
        // 没有创建进程，不消耗重试次数。
        schedule(tab.id, attempts: max(0, tab.reconnectAttempts - 1))
        pump()
        return false
    }

    func confirmed(_ tab: TerminalTab) {
        guard let model, !model.isQuitting, !tab.exited, !tab.isLocal,
              tab.connectionNotice?.isStarting == true || tab.connectionNotice == .interactive || tab.connectionNotice == .reattaching || tab.connectionNotice == .degraded else { return }
        let id = tab.id, item = entry(id)
        let recovered = item.since != nil
        item.isInFlight = false
        item.recoveryPending = false
        item.verification?.cancel()
        if item.route.isTunnel && !item.usedTunnel {
            item.usedTunnel = true
            model.persistSession()
        }
        item.isManual = false
        model.setSSH(id, recovered ? .recovered : .connected)
        if recovered {
            diagnostics.record(id, .recovered, attempt: tab.reconnectAttempts,
                               elapsed: item.since.map { max(0, Int(-$0.timeIntervalSinceNow)) },
                               path: diagnosticPath(for: item))
            announce(id)
        }
        let revision = item.revision
        item.stability?.cancel()
        item.stability = Task { [weak self, weak item] in
            try? await Task.sleep(for: .seconds(SSHReconnectPolicy.stable))
            guard !Task.isCancelled, let self, let item, item.revision == revision,
                  let model = self.model, !model.isQuitting, let current = model.tab(forSession: tab.sessionID),
                  current.connectionNotice == .recovered || current.connectionNotice == .connected else { return }
            item.since = nil
            model.setSSH(id, .connected, attempts: 0)
        }
        pump()
    }

    func failed(_ id: UUID, code: Int32?, lived: TimeInterval) {
        guard let model, !model.isQuitting, let tab = model.tabs.first(where: { $0.id == id }),
              !tab.isLocal, tab.hasTerminal, !tab.exited else { return }
        let item = entry(id)
        item.invalidate()
        item.isManual = false
        if item.failure == .helper {
            hostUnavailable(id)
            return
        }
        if item.isCustomCommand && item.failure.canRetry { item.failure = .remoteCommand }
        if tab.connectionNotice == .authenticating && (item.failure == .unknown || item.failure.isSharedConnectionClosed) {
            item.failure = .authentication
        } else if item.failure == .unknown && network?.isAvailable == false {
            item.failure = .offline
        }
        let attempts = item.recoveryPending ? 0 : tab.reconnectAttempts
        if item.since == nil || item.recoveryPending { item.since = Date() }
        item.recoveryPending = false
        diagnostics.record(id, .interrupted, failure: item.failure, exit: code, signal: item.signal,
                           attempt: tab.reconnectAttempts, elapsed: max(0, Int(lived)), path: diagnosticPath(for: item))
        announce(id)
        schedule(id, attempts: attempts)
        pump()
    }

    private func schedule(_ id: UUID, attempts: Int, savedDeadline: Date? = nil) {
        guard let model, let item = entries[id] else { return }
        item.due = nil
        if !item.failure.canRetry {
            model.setSSH(id, .requiresAttention(item.failure))
            return
        }
        guard SSHConnectionSettings.automatic else {
            item.isPausedBySettings = true
            diagnostics.record(id, .paused, attempt: attempts, path: diagnosticPath(for: item))
            model.setSSH(id, .failed(attempts))
            return
        }
        if network?.isAvailable == false {
            model.setSSH(id, .waitingForNetwork, attempts: attempts)
            return
        }
        if item.lacksRoute {
            guard -(item.since?.timeIntervalSinceNow ?? 0) < SSHReconnectPolicy.limit else {
                diagnostics.record(id, .failed, failure: .route, attempt: attempts, path: diagnosticPath(for: item))
                model.setSSH(id, .failed(attempts))
                return
            }
            model.setSSH(id, item.usedTunnel ? .waitingForVPN : .waitingForNetwork, attempts: attempts)
            // 部分 VPN 恢复使用相同接口和地址，只重查本机路由，不发探测包。
            item.due = Date().addingTimeInterval(30)
            return
        }
        guard let delay = SSHReconnectPolicy.delay(after: attempts, age: -(item.since?.timeIntervalSinceNow ?? 0),
                                                    failure: item.failure) else {
            diagnostics.record(id, .failed, failure: item.failure, attempt: attempts, path: diagnosticPath(for: item))
            model.setSSH(id, .failed(attempts))
            return
        }
        let next = Date().addingTimeInterval(delay)
        // 留出接回窗口，避免在恢复布局和输出的同时启动新的 SSH。
        if let savedDeadline {
            item.due = max(Date().addingTimeInterval(2), min(next, savedDeadline))
        } else {
            item.due = next
        }
        model.setSSH(id, .waiting(attempts), attempts: attempts, deadline: item.due)
    }

    func cancel(_ id: UUID) {
        guard let model, let tab = model.tabs.first(where: { $0.id == id }), tab.canCancelSSH else { return }
        let item = entry(id)
        item.invalidate()
        item.isManual = false
        item.isPausedBySettings = false
        item.recoveryPending = false
        pendingRecovery.remove(id)
        model.setSSH(id, .disconnected)
        if !tab.exited { SSHTerminalRegistry.cancelConnectionAttempt(tab.sessionID) }
        diagnostics.record(id, .stopped, path: diagnosticPath(for: item))
        pump()
    }

    func resumeAutomatic(_ id: UUID) {
        guard let model, !model.isQuitting, SSHConnectionSettings.automatic,
              let tab = model.tabs.first(where: { $0.id == id }), tab.exited,
              tab.connectionNotice == .disconnected else { return }
        let item = entry(id)
        item.invalidate()
        item.isManual = false
        item.since = Date()
        schedule(id, attempts: 0)
        pump()
    }

    func manual(_ id: UUID) {
        guard let model, !model.isQuitting, let tab = model.tabs.first(where: { $0.id == id }),
              tab.hasTerminal, !tab.isLocal, tab.exited else { return }
        let item = entry(id)
        guard !item.isManual || item.due == nil else { return }
        item.invalidate()
        item.isPausedBySettings = false
        item.since = Date()
        item.isManual = true
        item.recoveryPending = false
        item.due = Date()
        model.setSSH(id, .waiting(0), attempts: 0, deadline: item.due)
        pump()
    }

    /// 每次只发一个。到期任务先按手动、当前标签、可见分屏排序，之后按原定时间。
    private func pump() {
        timer?.cancel()
        timer = nil
        guard let model, !model.isQuitting else { return }
        let now = Date()
        let active = model.tabs.filter { entries[$0.id]?.isInFlight == true }
        let busy = Set(active.map { hostKey($0) })
        let window = model.mainWindow
        let visible = window.selectedTabID.flatMap { model.panelRow(for: $0, in: window) }?.leafIDs ?? []
        var wake: Date?
        var ready = [(tab: TerminalTab, priority: Int, due: Date)]()
        for tab in model.tabs where tab.exited {
            guard let item = entries[tab.id], let due = item.due else { continue }
            if !item.isManual && (!SSHConnectionSettings.automatic || settling || network?.isAvailable == false) { continue }
            if !item.isManual, let since = item.since, -since.timeIntervalSinceNow >= SSHReconnectPolicy.limit {
                item.due = nil
                diagnostics.record(tab.id, .failed, failure: item.failure, attempt: tab.reconnectAttempts,
                                   path: diagnosticPath(for: item))
                model.setSSH(tab.id, .failed(tab.reconnectAttempts))
                continue
            }
            if due > now {
                wake = min(wake ?? due, due)
                continue
            }
            if !item.isManual && item.lacksRoute {
                item.due = nil
                if item.address == nil {
                    model.setSSH(tab.id, .requiresAttention(.configuration))
                } else {
                    refreshRoute(tab.id, resume: true)
                }
                continue
            }
            guard active.count < SSHReconnectPolicy.parallel, !busy.contains(hostKey(tab)) else { continue }
            let priority = (item.isManual ? 0 : 3) + (tab.id == window.selectedTabID ? 0 : visible.contains(tab.id) ? 1 : 2)
            ready.append((tab, priority, due))
        }
        if let first = ready.min(by: { ($0.priority, $0.due) < ($1.priority, $1.due) }) {
            let id = first.tab.id
            if nextStart > now && (entries[id]?.isManual != true || !active.isEmpty) {
                wake = min(wake ?? nextStart, nextStart)
            } else if let item = entries[id] {
                item.due = nil
                item.isInFlight = true
                item.revision = UUID()
                let count = item.isManual ? 0 : first.tab.reconnectAttempts + 1
                diagnostics.record(id, .retry, attempt: count, path: diagnosticPath(for: item))
                nextStart = now.addingTimeInterval(Double.random(in: 0.2...0.5))
                let intent: TerminalLaunchIntent = item.isManual ? .manualReconnect : .automaticRetry
                model.launchSSHRetry(id, count: count, intent: intent)
                wake = min(wake ?? nextStart, nextStart)
            }
        }
        if let wake {
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0.01, wake.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                self?.pump()
            }
        }
    }

    private func hostKey(_ tab: TerminalTab) -> String {
        let alias = tab.alias ?? tab.sessionID
        return (entries[tab.id]?.hostName ?? model?.host(alias)?.hostName ?? alias).lowercased()
    }

    func networkChanged(_ state: NetworkRecoveryMonitor.State) {
        let previous = network
        guard state != previous else { return }
        network = state
        networkRevision = UUID()
        guard let model, !model.isQuitting else { return }
        settling = previous != nil && state.isAvailable
        let keys = Set(previous?.configuration ?? []).symmetricDifference(state.configuration)
        let baseChanged = previous?.isAvailable != state.isAvailable || keys.contains {
            !$0.contains("utun") && !$0.contains("ipsec") && !$0.contains("ppp")
        }
        let previousPath = previous.map { SSHDiagnostic.Path(network: $0) }
        let path = SSHDiagnostic.Path(network: state)
        for tab in model.tabs where tab.hasTerminal && !tab.isLocal {
            let item = entry(tab.id)
            if previous != nil && baseChanged { pendingRecovery.insert(tab.id) }
            // VPN 接口增减也要记录，但不因此重置其他会话的重试次数。
            if let previousPath, baseChanged || previousPath != path {
                diagnostics.record(tab.id, .networkChanged, path: path, previousPath: previousPath)
            }
            guard !state.isAvailable else { continue }
            if tab.exited && tab.reconnecting && !item.isManual {
                item.due = nil
                model.setSSH(tab.id, .waitingForNetwork)
            } else if tab.connectionNotice == .connected || tab.connectionNotice == .recovered {
                model.setSSH(tab.id, .degraded)
            }
        }
        pump()
    }

    // 单独的路由通知只更新诊断。同一目标共享一次查询，已有恢复检查的标签不受影响。
    func observeRoutes() {
        guard model?.isQuitting == false, network?.isAvailable == true, !settling else { return }
        let revision = networkRevision
        var lookups = [String: Task<SSHNetworkPath.Route, Never>]()
        for (id, item) in entries {
            guard let address = item.address, item.routeCheck == nil else { continue }
            let lookup = lookups[address] ?? Task { await SSHNetworkPath.lookup(address) }
            lookups[address] = lookup
            item.routeCheck = Task { [weak self, weak item] in
                let route = await lookup.value
                guard !Task.isCancelled, let self, let item else { return }
                item.routeCheck = nil
                guard self.networkRevision == revision, self.entries[id] === item,
                      item.address == address, self.model?.isQuitting == false else { return }
                self.recordRoute(route, for: id, item: item)
            }
        }
    }

    func refreshRoutesAfterWake() {
        // 唤醒本身不是网络恢复事件，不重置退避或重试次数。
        guard network?.isAvailable != false, !settling else { return }
        for (id, item) in entries where item.address != nil { refreshRoute(id) }
    }

    func recovered(force: Bool = false) {
        guard let model, !model.isQuitting, network?.isAvailable != false else { return }
        settling = false
        for tab in model.tabs where tab.hasTerminal && !tab.isLocal {
            let item = entry(tab.id)
            let affected = force || pendingRecovery.contains(tab.id) || tab.connectionNotice == .waitingForNetwork
            if affected && item.address == nil { resume(tab.id, changed: true) }
            else if item.address != nil { refreshRoute(tab.id, resume: affected, networkChanged: affected) }
        }
        pendingRecovery.removeAll()
        pump()
    }

    private func refreshRoute(_ id: UUID, resume: Bool = false, networkChanged: Bool = false) {
        guard let item = entries[id], let address = item.address else { return }
        item.cancelRouteCheck()
        let pathRevision = networkRevision
        let wasWaiting = model?.tabs.first(where: { $0.id == id })?.reconnecting == true
        // 新通知覆盖进行中的查询时，保留前一次查询承担的恢复任务。
        let needsResume = resume || (wasWaiting && item.due == nil)
        if needsResume && !item.isManual { item.due = nil }
        item.routeCheck = Task { [weak self, weak item] in
            let route = await SSHNetworkPath.lookup(address)
            guard !Task.isCancelled, let self, let item, self.entries[id] === item,
                  item.address == address, self.model?.isQuitting == false else { return }
            item.routeCheck = nil
            // 网络切换后由新一轮恢复查询接管，旧结果不能写回。
            if pathRevision != self.networkRevision && (self.settling || self.network?.isAvailable == false) { return }
            self.recordRoute(route, for: id, item: item)
            let previous = item.route
            let wasBlocked = item.lacksRoute
            let changed = previous != route
            item.route = route
            if route.isTunnel, let tab = self.model?.tabs.first(where: { $0.id == id }),
               !tab.exited && !item.usedTunnel {
                item.usedTunnel = true
                self.model?.persistSession()
            }
            let restored = wasBlocked && !item.lacksRoute && previous != .unknown
            if needsResume || restored || (changed && (wasWaiting || item.lacksRoute)) {
                self.resume(id, changed: restored || networkChanged)
            }
            self.pump()
        }
    }

    private func resume(_ id: UUID, changed: Bool) {
        guard let model, !model.isQuitting, let tab = model.tabs.first(where: { $0.id == id }),
              let item = entries[id] else { return }
        if !tab.exited {
            if item.lacksRoute && tab.connectionNotice == .connected { model.setSSH(id, .degraded) }
            if !item.lacksRoute && tab.connectionNotice == .degraded { model.setSSH(id, .connected) }
            if changed && item.isInFlight && SSHConnectionSettings.onRecovery { item.recoveryPending = true }
            return
        }
        guard !item.isManual, SSHConnectionSettings.automatic else { return }
        guard !item.isPausedBySettings else { return }
        let retry = changed && SSHConnectionSettings.onRecovery && !item.lacksRoute
        switch tab.connectionNotice {
        case .waiting, .waitingForNetwork, .waitingForVPN: break
        case .failed where retry && item.since != nil: break
        default: return
        }
        if retry { item.since = Date() }
        schedule(id, attempts: retry ? 0 : tab.reconnectAttempts)
    }

    private func preferencesChanged() {
        guard let model, !model.isQuitting else { return }
        for tab in model.tabs where tab.exited {
            guard let item = entries[tab.id], !item.isManual else { continue }
            if !SSHConnectionSettings.automatic && tab.reconnecting {
                item.invalidate()
                item.recoveryPending = false
                schedule(tab.id, attempts: tab.reconnectAttempts)
            } else if SSHConnectionSettings.automatic && item.isPausedBySettings {
                item.isPausedBySettings = false
                item.since = Date()
                schedule(tab.id, attempts: 0)
            }
        }
        pump()
    }

    private func announce(_ id: UUID) {
        changed.insert(id)
        guard announcement == nil else { return }
        announcement = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, let model = self.model, !model.isQuitting else { return }
            self.announcement = nil
            let tabs = model.tabs.filter { self.changed.contains($0.id) }
            self.changed.removeAll()
            guard tabs.count > 1, let window = MainWindowManager.shared.window(for: model.mainWindow) else { return }
            let restored = tabs.filter { $0.connectionNotice == .recovered }.count
            let message = restored == 0
                ? String(format: String(localized: "%lld SSH sessions interrupted"), tabs.count)
                : String(format: String(localized: "%lld of %lld SSH sessions restored"), restored, tabs.count)
            AppNotifications.show(title: "", message: message, level: restored == tabs.count ? .success : .warning, in: window)
        }
    }
}
