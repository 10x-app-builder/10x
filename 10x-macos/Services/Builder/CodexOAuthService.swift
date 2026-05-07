import Foundation

struct CodexOAuthCredentials: Equatable, Sendable {
    let accessToken: String
    let accountID: String?
    let isFedRAMP: Bool

    func apply(to request: inout URLRequest) {
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let accountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        }
        if isFedRAMP {
            request.setValue("true", forHTTPHeaderField: "X-OpenAI-Fedramp")
        }
    }
}

enum CodexOAuthError: LocalizedError {
    case missingAuthFile(String)
    case invalidAuthFile
    case unsupportedAuthMode(String?)
    case missingTokens
    case refreshFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingAuthFile(let path):
            return "Codex OAuth session not found at \(path). Run `codex login` or set CODEX_AUTH_FILE to a Codex auth.json file."
        case .invalidAuthFile:
            return "Codex OAuth auth.json is invalid."
        case .unsupportedAuthMode(let mode):
            let displayMode = mode?.isEmpty == false ? mode! : "missing"
            return "Codex OAuth generation requires Codex ChatGPT auth, but auth_mode is \(displayMode). Run `codex login` with ChatGPT auth."
        case .missingTokens:
            return "Codex OAuth auth.json is missing access and refresh tokens. Run `codex login` again."
        case .refreshFailed(let message):
            return "Codex OAuth token refresh failed: \(message)"
        }
    }
}

actor CodexOAuthService {
    static let shared = CodexOAuthService()

    private static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    private static let defaultRefreshTokenURL = "https://auth.openai.com/oauth/token"
    private static let refreshIntervalSeconds: TimeInterval = 8 * 24 * 60 * 60

    private let authFileURL: URL
    private let refreshTokenURL: URL
    private let session: URLSession

    init(
        authFileURL: URL? = nil,
        refreshTokenURL: URL? = nil,
        session: URLSession? = nil
    ) {
        self.authFileURL = authFileURL ?? Self.defaultAuthFileURL()
        let overrideURL = ProcessInfo.processInfo.environment["CODEX_REFRESH_TOKEN_URL_OVERRIDE"]
            .flatMap(URL.init(string:))
        self.refreshTokenURL = refreshTokenURL
            ?? overrideURL
            ?? URL(string: Self.defaultRefreshTokenURL)!
        self.session = session ?? URLSession(configuration: .default)
    }

    func hasUsableSession() async -> Bool {
        do {
            let authJSON = try loadAuthJSON()
            guard Self.isSupportedAuthMode(authJSON) else { return false }
            _ = try Self.credentials(from: authJSON)
            return true
        } catch {
            return false
        }
    }

    func validCredentials(forceRefresh: Bool = false) async throws -> CodexOAuthCredentials {
        var authJSON = try loadAuthJSON()
        let mode = Self.authMode(in: authJSON)
        guard Self.isSupportedAuthMode(authJSON) else {
            throw CodexOAuthError.unsupportedAuthMode(mode)
        }

        let credentials = try Self.credentials(from: authJSON)
        let refreshToken = try Self.refreshToken(from: authJSON)
        let lastRefresh = Self.lastRefreshDate(in: authJSON)

        if forceRefresh || Self.shouldRefresh(accessToken: credentials.accessToken, lastRefresh: lastRefresh) {
            authJSON = try await refresh(authJSON: authJSON, refreshToken: refreshToken)
        }

        return try Self.credentials(from: authJSON)
    }

    private func loadAuthJSON() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: authFileURL.path) else {
            throw CodexOAuthError.missingAuthFile(authFileURL.path)
        }
        let data = try Data(contentsOf: authFileURL)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexOAuthError.invalidAuthFile
        }
        return json
    }

    private func refresh(authJSON: [String: Any], refreshToken: String) async throws -> [String: Any] {
        var request = URLRequest(url: refreshTokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        request.httpBody = Self.formURLEncodedBody([
            "client_id": Self.clientID,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
        ])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw CodexOAuthError.refreshFailed(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CodexOAuthError.refreshFailed("Invalid response.")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw CodexOAuthError.refreshFailed(Self.errorMessage(from: data))
        }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexOAuthError.refreshFailed("Invalid JSON response.")
        }

        var updated = authJSON
        var tokens = (updated["tokens"] as? [String: Any]) ?? [:]
        if let idToken = Self.nonEmptyString(payload["id_token"]) {
            tokens["id_token"] = idToken
        }
        if let accessToken = Self.nonEmptyString(payload["access_token"]) {
            tokens["access_token"] = accessToken
        }
        if let refreshedToken = Self.nonEmptyString(payload["refresh_token"]) {
            tokens["refresh_token"] = refreshedToken
        }
        updated["tokens"] = tokens
        updated["last_refresh"] = Self.iso8601String(from: Date())

        try saveAuthJSON(updated)
        return updated
    }

    private func saveAuthJSON(_ authJSON: [String: Any]) throws {
        guard JSONSerialization.isValidJSONObject(authJSON) else {
            throw CodexOAuthError.invalidAuthFile
        }
        if let parent = authFileURL.deletingLastPathComponent().path.nilIfEmpty {
            try FileManager.default.createDirectory(
                atPath: parent,
                withIntermediateDirectories: true
            )
        }
        let data = try JSONSerialization.data(withJSONObject: authJSON, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: authFileURL, options: [.atomic])
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: authFileURL.path
        )
    }

    static func credentials(from authJSON: [String: Any]) throws -> CodexOAuthCredentials {
        guard let tokens = authJSON["tokens"] as? [String: Any],
              let accessToken = nonEmptyString(tokens["access_token"]) else {
            throw CodexOAuthError.missingTokens
        }

        let idToken = nonEmptyString(tokens["id_token"])
        let authClaims = idToken.flatMap(chatGPTAuthClaims(from:))
            ?? chatGPTAuthClaims(from: accessToken)
        let accountID = nonEmptyString(tokens["account_id"])
            ?? nonEmptyString(authClaims?["chatgpt_account_id"])
        let isFedRAMP = (authClaims?["chatgpt_account_is_fedramp"] as? Bool) ?? false

        return CodexOAuthCredentials(
            accessToken: accessToken,
            accountID: accountID,
            isFedRAMP: isFedRAMP
        )
    }

    static func shouldRefresh(
        accessToken: String,
        lastRefresh: Date?,
        now: Date = Date()
    ) -> Bool {
        if let expiration = jwtExpirationDate(accessToken), expiration <= now {
            return true
        }
        guard let lastRefresh else { return false }
        return lastRefresh < now.addingTimeInterval(-refreshIntervalSeconds)
    }

    static func jwtExpirationDate(_ jwt: String) -> Date? {
        guard let payload = jwtPayload(jwt),
              let exp = payload["exp"] as? TimeInterval else {
            return nil
        }
        return Date(timeIntervalSince1970: exp)
    }

    static func jwtPayload(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[1].isEmpty else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 {
            payload.append("=")
        }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    static func chatGPTAuthClaims(from jwt: String) -> [String: Any]? {
        jwtPayload(jwt)?["https://api.openai.com/auth"] as? [String: Any]
    }

    private static func refreshToken(from authJSON: [String: Any]) throws -> String {
        guard let tokens = authJSON["tokens"] as? [String: Any],
              let refreshToken = nonEmptyString(tokens["refresh_token"]) else {
            throw CodexOAuthError.missingTokens
        }
        return refreshToken
    }

    private static func authMode(in authJSON: [String: Any]) -> String? {
        nonEmptyString(authJSON["auth_mode"])
    }

    private static func isSupportedAuthMode(_ authJSON: [String: Any]) -> Bool {
        guard let mode = authMode(in: authJSON)?.lowercased() else {
            return authJSON["tokens"] != nil
        }
        return mode == "chatgpt" || mode == "chatgptauthtokens"
    }

    private static func lastRefreshDate(in authJSON: [String: Any]) -> Date? {
        guard let rawValue = nonEmptyString(authJSON["last_refresh"]) else { return nil }
        return iso8601Date(from: rawValue)
    }

    private static func defaultAuthFileURL() -> URL {
        let environment = ProcessInfo.processInfo.environment
        if let authFile = nonEmptyString(environment["CODEX_AUTH_FILE"]) {
            return URL(fileURLWithPath: NSString(string: authFile).expandingTildeInPath)
        }
        if let codexHome = nonEmptyString(environment["CODEX_HOME"]) {
            return URL(fileURLWithPath: NSString(string: codexHome).expandingTildeInPath)
                .appendingPathComponent("auth.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex")
            .appendingPathComponent("auth.json")
    }

    private static func iso8601Date(from value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }

    private static func iso8601String(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func errorMessage(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = nonEmptyString(json["message"]) {
                return message
            }
            if let error = json["error"] as? [String: Any],
               let message = nonEmptyString(error["message"]) {
                return message
            }
            if let error = nonEmptyString(json["error"]) {
                return error
            }
        }
        return String(data: data, encoding: .utf8)?.nilIfEmpty ?? "Unknown error."
    }

    private static func formURLEncodedBody(_ values: [String: String]) -> Data {
        var components = URLComponents()
        components.queryItems = values
            .sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        return Data((components.percentEncodedQuery ?? "").utf8)
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
