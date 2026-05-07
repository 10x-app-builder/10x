import Foundation

struct CodexOAuthModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let description: String
}

enum Config {
    private static let codexOAuthModelUserDefaultsKey = "CodexOAuthModel"
    static let defaultCodexOAuthModel = "gpt-5.5"
    static let codexOAuthModelOptions: [CodexOAuthModelOption] = [
        .init(
            id: "gpt-5.5",
            title: "GPT-5.5",
            description: "Frontier model for complex coding and larger changes."
        ),
        .init(
            id: "gpt-5.4",
            title: "GPT-5.4",
            description: "Strong everyday coding model."
        ),
        .init(
            id: "gpt-5.4-mini",
            title: "GPT-5.4 Mini",
            description: "Faster, cheaper model for simple edits."
        ),
        .init(
            id: "gpt-5.3-codex",
            title: "GPT-5.3 Codex",
            description: "Codex-optimized model for agentic coding."
        ),
        .init(
            id: "gpt-5.2",
            title: "GPT-5.2",
            description: "Stable professional-work model."
        ),
    ]

    // For public builds, defaults are intentionally inert placeholders.
    // Override them with environment variables or Xcode build settings before shipping.
    static var apiBaseURL: String {
        let rawValue = ProcessInfo.processInfo.environment["API_BASE_URL"]
            ?? Bundle.main.infoDictionary?["API_BASE_URL"] as? String
            ?? "http://localhost:8000"

        return normalizedBaseURL(rawValue)
    }

    static var useCodexOAuthGeneration: Bool {
        #if DEBUG
        let defaultValue = true
        #else
        let defaultValue = false
        #endif

        return boolValue(for: "USE_CODEX_OAUTH_GENERATION", defaultValue: defaultValue)
            || boolValue(for: "CODEX_OAUTH_GENERATION", defaultValue: false)
    }

    static var requiresSignIn: Bool {
        #if DEBUG
        boolValue(for: "REQUIRE_SIGN_IN", defaultValue: false)
        #else
        boolValue(for: "REQUIRE_SIGN_IN", defaultValue: true)
        #endif
    }

    static var codexOAuthModel: String {
        externalStringValue(for: "CODEX_OAUTH_MODEL")
            ?? storedCodexOAuthModel
            ?? defaultCodexOAuthModel
    }

    static var isCodexOAuthModelExternallyConfigured: Bool {
        externalStringValue(for: "CODEX_OAUTH_MODEL") != nil
    }

    static var storedCodexOAuthModel: String? {
        let rawValue = UserDefaults.standard.string(forKey: codexOAuthModelUserDefaultsKey)
        return normalizedCodexOAuthModel(rawValue)
    }

    static func setCodexOAuthModel(_ model: String) {
        let normalized = normalizedCodexOAuthModel(model) ?? defaultCodexOAuthModel
        UserDefaults.standard.set(normalized, forKey: codexOAuthModelUserDefaultsKey)
    }

    static var codexResponsesBaseURL: String {
        normalizedBaseURL(
            stringValue(
                for: "CODEX_RESPONSES_BASE_URL",
                defaultValue: "https://chatgpt.com/backend-api/codex"
            )
        )
    }

    static let apiVersion = "v1"
    static let creditUnits = "normalized"
    static let platform = "macos"
    static var billingTestMode: Bool {
        boolValue(for: "BILLING_TEST_MODE", defaultValue: false)
    }

    static var paymentsEnabled: Bool {
        boolValue(for: "PAYMENTS_ENABLED", defaultValue: true)
    }

    static var signupBonusEnabled: Bool {
        boolValue(for: "SIGNUP_BONUS_ENABLED", defaultValue: true)
    }

    static var useNativeAppleSignIn: Bool {
        let rawValue = ProcessInfo.processInfo.environment["USE_NATIVE_APPLE_SIGN_IN"]
            ?? Bundle.main.infoDictionary?["USE_NATIVE_APPLE_SIGN_IN"] as? String
            ?? "false"

        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "y", "on":
            return true
        case "0", "false", "no", "n", "off":
            return false
        default:
            return false
        }
    }

    static var appVersion: String {
        ProcessInfo.processInfo.environment["APP_VERSION"]
            ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            ?? "0"
    }

    static var appBuild: String {
        ProcessInfo.processInfo.environment["APP_BUILD"]
            ?? Bundle.main.infoDictionary?["CFBundleVersion"] as? String
            ?? "0"
    }

    static var sparkleFeedURL: String {
        ProcessInfo.processInfo.environment["SPARKLE_FEED_URL"]
            ?? Bundle.main.infoDictionary?["SUFeedURL"] as? String
            ?? "https://downloads.example.invalid/appcast.xml"
    }

    static var defaultUpdateChannel: AppUpdateChannel {
        AppUpdateChannel.defaultChannel()
    }

    static var hostedAppsBaseURL: String {
        normalizedBaseURL(
            ProcessInfo.processInfo.environment["HOSTED_APPS_BASE_URL"]
                ?? "https://apps.example.invalid"
        )
    }

    static var hostedAppsDisplayHost: String {
        URL(string: hostedAppsBaseURL)?.host ?? "apps.example.invalid"
    }

    static var supabaseURL: String {
        ProcessInfo.processInfo.environment["SUPABASE_URL"]
            ?? Bundle.main.infoDictionary?["SUPABASE_URL"] as? String
            ?? "https://your-project-ref.supabase.co"
    }

    static var supabaseAnonKey: String {
        ProcessInfo.processInfo.environment["SUPABASE_ANON_KEY"]
            ?? Bundle.main.infoDictionary?["SUPABASE_ANON_KEY"] as? String
            ?? "sb_publishable_your_key"
    }

    private static func boolValue(for key: String, defaultValue: Bool) -> Bool {
        let fallback = defaultValue ? "true" : "false"
        let rawValue = ProcessInfo.processInfo.environment[key]
            ?? Bundle.main.infoDictionary?[key] as? String
            ?? fallback

        switch rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "y", "on":
            return true
        case "0", "false", "no", "n", "off":
            return false
        default:
            return defaultValue
        }
    }

    private static func stringValue(for key: String, defaultValue: String) -> String {
        let rawValue = externalStringValue(for: key) ?? defaultValue
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultValue : trimmed
    }

    private static func externalStringValue(for key: String) -> String? {
        let rawValue = ProcessInfo.processInfo.environment[key]
            ?? Bundle.main.infoDictionary?[key] as? String
        let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }

    private static func normalizedCodexOAuthModel(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        return codexOAuthModelOptions.contains { $0.id == trimmed } ? trimmed : nil
    }

    private static func normalizedBaseURL(_ value: String) -> String {
        var normalized = value
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }
}
