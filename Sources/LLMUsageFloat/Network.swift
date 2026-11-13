import Foundation
import Network

enum NetworkErrors {
    static func isTransient(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        switch code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut,
             .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .internationalRoamingOff, .dataNotAllowed, .callIsActive:
            return true
        default:
            return false
        }
    }
}

final class NetworkMonitor: @unchecked Sendable {
    static let shared = NetworkMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "dev.local.llmusagefloat.network")
    private let lock = NSLock()
    private var started = false
    private var receivedUpdate = false
    private var satisfied = true
    private var callback: (@MainActor () -> Void)?

    var isSatisfied: Bool { lock.withLock { satisfied } }

    var onBecameAvailable: (@MainActor () -> Void)? {
        get { lock.withLock { callback } }
        set { lock.withLock { callback = newValue } }
    }

    func start() {
        let shouldStart = lock.withLock {
            guard !started else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let callback = self.lock.withLock { () -> (@MainActor () -> Void)? in
                let nowSatisfied = path.status == .satisfied
                let becameAvailable = self.receivedUpdate && !self.satisfied && nowSatisfied
                self.receivedUpdate = true
                self.satisfied = nowSatisfied
                return becameAvailable ? self.callback : nil
            }
            if let callback {
                Task { @MainActor in callback() }
            }
        }
        monitor.start(queue: queue)
    }
}
