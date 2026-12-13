//
//  Reachability.swift
//  Aidoku
//
//  Created by Skitty on 6/1/22.
//

import Foundation
import SystemConfiguration
import Network

enum NetworkDataType {
    case none
    case cellular
    case wifi
}

actor Reachability {
    static let shared = Reachability()

    private final class SharedPathState: @unchecked Sendable {
        static let shared = SharedPathState()

        private let lock = NSLock()
        private let queue = DispatchQueue(label: "ReachabilityMonitorQueue")
        private let monitor = NWPathMonitor()
        private var cachedType: NetworkDataType?
        private var observers: [UUID: @MainActor @Sendable (NetworkDataType) -> Void] = [:]

        private init() {
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                let connectionType = Self.connectionType(for: path)
                let currentObservers: [@MainActor @Sendable (NetworkDataType) -> Void]
                self.lock.lock()
                self.cachedType = connectionType
                currentObservers = Array(self.observers.values)
                self.lock.unlock()

                if !currentObservers.isEmpty {
                    Task { @MainActor in
                        for observer in currentObservers {
                            observer(connectionType)
                        }
                    }
                }
            }
            monitor.start(queue: queue)
        }

        private static func connectionType(for path: NWPath) -> NetworkDataType {
            guard path.status == .satisfied else { return .none }
            if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
                return .wifi
            } else if path.usesInterfaceType(.cellular) {
                return .cellular
            } else {
                // Other satisfied interfaces (e.g. loopback / VPN / simulator) default to wifi
                return .wifi
            }
        }

        func currentConnectionType() -> NetworkDataType {
            lock.lock()
            let cached = cachedType
            lock.unlock()
            if let cached {
                return cached
            }
            // Instant kernel route-table check (zero-address sockaddr_in: no DNS lookup)
            var zeroAddress = sockaddr_in()
            zeroAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            zeroAddress.sin_family = sa_family_t(AF_INET)
            guard let reachability = withUnsafePointer(to: &zeroAddress, { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    SCNetworkReachabilityCreateWithAddress(kCFAllocatorDefault, $0)
                }
            }) else {
                return .none
            }
            var rawFlags: UInt32 = 0
            guard SCNetworkReachabilityGetFlags(reachability, &rawFlags) else {
                return .none
            }
            let flags = SCNetworkReachabilityFlags(rawValue: rawFlags)
            guard flags.contains(.reachable) else {
                return .none
            }
            return flags.contains(.isWWAN) ? .cellular : .wifi
        }

        func register(_ handle: @escaping @MainActor @Sendable (NetworkDataType) -> Void) -> UUID {
            let id = UUID()
            lock.lock()
            observers[id] = handle
            let cached = cachedType
            lock.unlock()

            if let cached {
                Task { @MainActor in
                    handle(cached)
                }
            }
            return id
        }

        func unregister(_ id: UUID) {
            lock.lock()
            observers.removeValue(forKey: id)
            lock.unlock()
        }
    }

    nonisolated static func getConnectionType() -> NetworkDataType {
        SharedPathState.shared.currentConnectionType()
    }

    func registerConnectionTypeObserver(
        _ handle: @escaping @MainActor @Sendable (NetworkDataType) -> Void
    ) -> UUID {
        SharedPathState.shared.register(handle)
    }

    func unregisterConnectionTypeObserver(_ id: UUID) {
        SharedPathState.shared.unregister(id)
    }
}
