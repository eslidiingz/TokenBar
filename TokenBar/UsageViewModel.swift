import Foundation
import Combine

@MainActor
final class UsageViewModel: ObservableObject {
    @Published private(set) var claude: ProviderUsage = .placeholder(.claude)
    @Published private(set) var codex: ProviderUsage = .placeholder(.codex)
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false

    /// Codex has never signed in on this Mac, so it is left out of both the
    /// menu bar and the popover instead of showing a permanent error.
    @Published private(set) var codexAvailable = CodexUsageService.isConfigured
    /// Google's Code Assist (Antigravity) — shown only once it has signed in on
    /// this Mac, the same way Codex is.
    @Published private(set) var antigravity: ProviderUsage = .placeholder(.antigravity)
    @Published private(set) var antigravityAvailable = AntigravityUsageService.isConfigured

    private let claudeService = UsageService()
    private let codexService = CodexUsageService()
    private let antigravityService = AntigravityUsageService()

    private var refreshTimer: Timer?
    private var claudeLoginWatch: Timer?
    private var codexLoginWatch: Timer?
    private var antigravityLoginWatch: Timer?

    /// The percentages the menu bar shows for a provider, short window first.
    func menuBarTexts(for provider: AIProvider) -> [String] {
        usage(for: provider).menuBarPercentTexts
    }

    func usage(for provider: AIProvider) -> ProviderUsage {
        switch provider {
        case .claude: return claude
        case .codex: return codex
        case .antigravity: return antigravity
        }
    }

    /// The providers the menu bar draws, in order. Claude always shows; Codex
    /// and Antigravity each appear once they have signed in on this Mac.
    var visibleProviders: [AIProvider] {
        var providers: [AIProvider] = [.claude]
        if codexAvailable { providers.append(.codex) }
        if antigravityAvailable { providers.append(.antigravity) }
        return providers
    }

    func start(refreshEvery seconds: TimeInterval) {
        refresh()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true

        Task {
            // Re-checked every poll so a first-time sign-in lights a provider
            // up without restarting the app.
            let codexConfigured = CodexUsageService.isConfigured
            if codexConfigured != codexAvailable { codexAvailable = codexConfigured }
            let antigravityConfigured = AntigravityUsageService.isConfigured
            if antigravityConfigured != antigravityAvailable { antigravityAvailable = antigravityConfigured }

            async let claudeResult = fetchClaude()
            async let codexResult = codexConfigured ? fetchCodex() : ProviderUsage.placeholder(.codex)
            async let antigravityResult = antigravityConfigured ? fetchAntigravity() : ProviderUsage.placeholder(.antigravity)

            claude = await claudeResult
            codex = await codexResult
            antigravity = await antigravityResult
            lastUpdated = Date()
            isRefreshing = false
        }
    }

    private func fetchClaude() async -> ProviderUsage {
        do { return try await claudeService.fetchUsage() }
        catch { return .error(.claude, error) }
    }

    private func fetchCodex() async -> ProviderUsage {
        do { return try await codexService.fetchUsage() }
        catch { return .error(.codex, error) }
    }

    private func fetchAntigravity() async -> ProviderUsage {
        do { return try await antigravityService.fetchUsage() }
        catch { return .error(.antigravity, error) }
    }

    /// Launches the CLI's login flow in Terminal, then watches the credentials
    /// file so usage refreshes automatically once the user finishes signing in.
    func signIn(_ provider: AIProvider) {
        do {
            try LoginLauncher.launchLogin(for: provider)
            let watch = LoginLauncher.watchForChange(at: LoginLauncher.credentialsURL(for: provider)) { [weak self] in
                self?.refresh()
            }
            switch provider {
            case .claude:
                claudeLoginWatch?.invalidate()
                claudeLoginWatch = watch
            case .codex:
                codexLoginWatch?.invalidate()
                codexLoginWatch = watch
            case .antigravity:
                antigravityLoginWatch?.invalidate()
                antigravityLoginWatch = watch
            }
        } catch {
            let usage = ProviderUsage.error(provider, error)
            switch provider {
            case .claude: claude = usage
            case .codex: codex = usage
            case .antigravity: antigravity = usage
            }
        }
    }

    deinit {
        refreshTimer?.invalidate()
        claudeLoginWatch?.invalidate()
        codexLoginWatch?.invalidate()
        antigravityLoginWatch?.invalidate()
    }
}
