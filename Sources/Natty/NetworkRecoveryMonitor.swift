import Foundation
import Darwin
import Network
import SystemConfiguration

/// 同时观察可达性与接口地址：VPN 保持在线时，底层 Wi-Fi / 有线网络仍可能切换。
@MainActor
final class NetworkRecoveryMonitor {
    struct State: Equatable {
        var isAvailable: Bool
        // 地址和网关只用于内存中比较。诊断单独取接口名，不能持久化 configuration。
        var configuration: [String]
        var primaryInterfaces: [String] = []
        var interfaces: [String] = []
    }

    private let onRecovery: () -> Void
    var onChange: ((State) -> Void)?
    var onRouteChange: (() -> Void)?
    private let monitor = NWPathMonitor()
    private var store: SCDynamicStore?
    private var source: CFRunLoopSource?
    private var routeSource: DispatchSourceRead?
    private var routeTask: Task<Void, Never>?
    private var previousState: State?
    private var recoveryTask: Task<Void, Never>?

    init(onRecovery: @escaping () -> Void) {
        self.onRecovery = onRecovery
    }

    func start() {
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "Natty network recovery" as CFString, { _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<NetworkRecoveryMonitor>.fromOpaque(context).takeUnretainedValue().readState()
            }
        }, &context)
        if let store {
            SCDynamicStoreSetNotificationKeys(store, Self.globalKeys as CFArray, Self.interfacePatterns as CFArray)
            source = SCDynamicStoreCreateRunLoopSource(nil, store, 0)
            if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        }
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in self?.readState() }
        }
        monitor.start(queue: .main)
        observeRouteChanges()
    }

    // 分流 VPN 可能在接口上线后才单独下发主机路由。只读本机路由消息头，不读取目的地址。
    private func observeRouteChanges() {
        guard onRouteChange != nil, routeSource == nil else { return }
        let fd = socket(PF_ROUTE, SOCK_RAW, AF_UNSPEC)
        // 系统限制路由通知时仍沿用接口变化、唤醒及启动前的路由检查。
        guard fd >= 0 else { return }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { close(fd); return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            var header = rt_msghdr()
            let size = MemoryLayout<rt_msghdr>.size
            var isChanged = false
            // 限制单次处理量，过滤 ARP、派生缓存和自身 route get 产生的查询消息。
            for _ in 0..<64 {
                let count = recv(fd, &header, size, MSG_DONTWAIT)
                guard count > 0 else { break }
                guard count == size, header.rtm_version == RTM_VERSION, header.rtm_errno == 0,
                      header.rtm_flags & (RTF_LLINFO | RTF_WASCLONED) == 0 else { continue }
                switch Int32(header.rtm_type) {
                case RTM_ADD, RTM_DELETE, RTM_CHANGE, RTM_REDIRECT: isChanged = true
                default: break
                }
            }
            if isChanged { self?.receiveRouteChange() }
        }
        routeSource = source
        source.resume()
    }

    func receiveRouteChange() {
        guard previousState?.isAvailable == true, recoveryTask == nil, routeTask == nil else { return }
        routeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.routeTask = nil
            self.onRouteChange?()
        }
    }

    private static let globalKeys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]
    private static let interfacePatterns = ["State:/Network/Interface/.*/IPv4", "State:/Network/Interface/.*/IPv6"]

    private func readState() {
        let path = monitor.currentPath
        var configuration = path.availableInterfaces.map { $0.name }.sorted()
        var interfaces = Set(configuration)
        var primary = Set<String>()
        if let store,
           let values = SCDynamicStoreCopyMultiple(store, Self.globalKeys as CFArray,
                                                   Self.interfacePatterns as CFArray) as? [String: [String: Any]] {
            for key in values.keys.sorted() {
                guard let value = values[key] else { continue }
                if NetworkRecoveryMonitor.globalKeys.contains(key), let name = value["PrimaryInterface"] as? String {
                    primary.insert(name)
                } else if key.hasPrefix("State:/Network/Interface/"),
                          let name = key.split(separator: "/").dropLast().last {
                    // 分流 VPN 可能只出现在接口列表，不是系统默认出口。
                    interfaces.insert(String(name))
                }
                // 只比较连接相关字段，排除租约刷新等不改变网络的通知。
                for field in ["Addresses", "Router", "PrimaryInterface"] {
                    if let text = value[field] as? String { configuration.append("\(key)/\(field)=\(text)") }
                    if let addresses = value[field] as? [String] {
                        configuration.append("\(key)/\(field)=\(addresses.sorted().joined(separator: ","))")
                    }
                }
            }
        }
        receive(State(isAvailable: path.status == .satisfied, configuration: configuration,
                      primaryInterfaces: primary.sorted(), interfaces: interfaces.sorted()))
    }

    /// 与系统回调共用的入口，允许测试离线、恢复和 VPN 下的接口切换。
    func receive(_ state: State) {
        let previous = previousState
        previousState = state
        guard state != previous else { return }
        // 接口变更稳定后会统一刷新路由，无需再单独查询。
        routeTask?.cancel()
        routeTask = nil
        onChange?(state)
        recoveryTask?.cancel()
        recoveryTask = nil
        guard previous != nil, state.isAvailable else { return }
        recoveryTask = Task { [weak self] in
            // 等地址、路由与 VPN 的连续通知稳定下来，只恢复一次。
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.recoveryTask = nil
            self.onRecovery()
        }
    }

    func refresh() { readState() }

    deinit {
        routeTask?.cancel()
        routeSource?.cancel()
        recoveryTask?.cancel()
        monitor.cancel()
        if let source { CFRunLoopSourceInvalidate(source) }
    }
}
