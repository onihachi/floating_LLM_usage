import Foundation
import Combine

/// Holds the latest usage for each provider and drives refreshes.
@MainActor
final class UsageStore: ObservableObject {
    @Published var claude = ProviderStatus()
    @Published var codex = ProviderStatus()

    private enum Provider { case claude, codex }
    private var retryAttempts: [Provider: Int] = [:]
    private var retryTasks: [Provider: Task<Void, Never>] = [:]
    private var loginWatch: Task<Void, Never>?

    /// - Parameter force: user-initiated refresh; bypasses the Claude
    ///   credential-lookup backoff so a fresh login is picked up immediately.
    func refreshAll(force: Bool = false) {
        refreshClaude(force: force)
        refreshCodex()
    }

    func refreshClaude(force: Bool = false) {
        refresh(\.claude, provider: .claude) { try await ClaudeProvider.fetch(force: force) }
    }

    func refreshCodex() {
        refresh(\.codex, provider: .codex) { try await CodexProvider.fetch() }
    }

    func watchForDedicatedLogin() {
        loginWatch?.cancel()
        loginWatch = Task { [weak self] in
            for _ in 0..<40 {
                do {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                } catch { return }
                let ready = await Task.detached(priority: .utility) {
                    ClaudeProvider.hasFreshDedicatedCredentials()
                }.value
                guard !Task.isCancelled else { return }
                if ready {
                    ClaudeProvider.clearCredentialCache()
                    self?.refreshClaude(force: true)
                    return
                }
            }
        }
    }

    private func resetRetry(for provider: Provider) {
        retryTasks.removeValue(forKey: provider)?.cancel()
        retryAttempts[provider] = nil
    }

    private func scheduleRetry(for provider: Provider) {
        retryTasks.removeValue(forKey: provider)?.cancel()
        let delays: [UInt64] = [15, 30, 60, 120, 300]
        let attempt = retryAttempts[provider] ?? 0
        let delay = delays[min(attempt, delays.count - 1)]
        retryAttempts[provider] = min(attempt + 1, delays.count - 1)
        retryTasks[provider] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay * 1_000_000_000)
            } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.retryTasks[provider] = nil
            switch provider {
            case .claude: self.refreshClaude()
            case .codex: self.refreshCodex()
            }
        }
    }

    private func refresh(
        _ keyPath: ReferenceWritableKeyPath<UsageStore, ProviderStatus>,
        provider: Provider,
        using fetch: @escaping @Sendable () async throws -> ProviderResult
    ) {
        guard !self[keyPath: keyPath].isLoading else { return }
        self[keyPath: keyPath].isLoading = true

        Task {
            do {
                let result = try await fetch()
                resetRetry(for: provider)
                var status = self[keyPath: keyPath]
                status.windows = result.windows
                status.plan = result.plan ?? status.plan
                status.note = result.note
                status.errorMessage = nil
                status.updatedAt = Date()
                status.isLoading = false
                self[keyPath: keyPath] = status
            } catch {
                var status = self[keyPath: keyPath]
                if NetworkErrors.isTransient(error) {
                    if status.windows.isEmpty {
                        status.errorMessage = "ネットワーク接続待ち…"
                        status.note = nil
                    } else {
                        status.errorMessage = nil
                        status.note = status.updatedAt.map {
                            "オフライン · " + Format.clock.string(from: $0) + " の値"
                        } ?? "オフライン"
                    }
                    scheduleRetry(for: provider)
                } else {
                    resetRetry(for: provider)
                    status.errorMessage = error.localizedDescription
                    status.note = nil
                }
                status.isLoading = false
                self[keyPath: keyPath] = status
            }
        }
    }
}
