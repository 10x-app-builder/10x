import XCTest
@testable import TenXAppCore

final class CodexOAuthServiceTests: XCTestCase {
    func testCredentialsExtractAccountRoutingFromIDToken() throws {
        let idToken = try makeJWT(payload: [
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "workspace-123",
                "chatgpt_account_is_fedramp": true,
            ],
        ])
        let authJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "id_token": idToken,
                "access_token": "access-token",
                "refresh_token": "refresh-token",
            ],
        ]

        let credentials = try CodexOAuthService.credentials(from: authJSON)

        XCTAssertEqual(credentials.accessToken, "access-token")
        XCTAssertEqual(credentials.accountID, "workspace-123")
        XCTAssertTrue(credentials.isFedRAMP)
    }

    func testCredentialsPreferStoredAccountID() throws {
        let idToken = try makeJWT(payload: [
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "claim-workspace",
            ],
        ])
        let authJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "id_token": idToken,
                "access_token": "access-token",
                "refresh_token": "refresh-token",
                "account_id": "stored-workspace",
            ],
        ]

        let credentials = try CodexOAuthService.credentials(from: authJSON)

        XCTAssertEqual(credentials.accountID, "stored-workspace")
    }

    func testShouldRefreshExpiredAccessToken() throws {
        let expiredToken = try makeJWT(payload: [
            "exp": Date().addingTimeInterval(-60).timeIntervalSince1970,
        ])

        XCTAssertTrue(CodexOAuthService.shouldRefresh(accessToken: expiredToken, lastRefresh: nil))
    }

    func testShouldRefreshOldLastRefreshWhenAccessTokenHasNoExpiration() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let oldRefresh = now.addingTimeInterval(-(9 * 24 * 60 * 60))
        let recentRefresh = now.addingTimeInterval(-60)

        XCTAssertTrue(CodexOAuthService.shouldRefresh(accessToken: "opaque-token", lastRefresh: oldRefresh, now: now))
        XCTAssertFalse(CodexOAuthService.shouldRefresh(accessToken: "opaque-token", lastRefresh: recentRefresh, now: now))
        XCTAssertFalse(CodexOAuthService.shouldRefresh(accessToken: "opaque-token", lastRefresh: nil, now: now))
    }

    func testCredentialsApplyCodexHeaders() {
        var request = URLRequest(url: URL(string: "https://example.com")!)
        let credentials = CodexOAuthCredentials(
            accessToken: "access-token",
            accountID: "workspace-123",
            isFedRAMP: true
        )

        credentials.apply(to: &request)

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-ID"), "workspace-123")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-OpenAI-Fedramp"), "true")
    }

    func testRefreshUsesFormEncodedOAuthRequest() async throws {
        CodexOAuthURLProtocolStub.reset()
        let authFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-auth-\(UUID().uuidString).json")
        let authJSON: [String: Any] = [
            "auth_mode": "chatgpt",
            "tokens": [
                "access_token": "old-access-token",
                "refresh_token": "refresh token/with symbols",
            ],
        ]
        let authData = try JSONSerialization.data(withJSONObject: authJSON, options: [.sortedKeys])
        try authData.write(to: authFileURL, options: .atomic)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: authFileURL)
        }

        CodexOAuthURLProtocolStub.responseData = try JSONSerialization.data(withJSONObject: [
            "access_token": "new-access-token",
            "refresh_token": "new-refresh-token",
        ], options: [.sortedKeys])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CodexOAuthURLProtocolStub.self]
        let service = CodexOAuthService(
            authFileURL: authFileURL,
            refreshTokenURL: URL(string: "https://example.test/oauth/token")!,
            session: URLSession(configuration: configuration)
        )

        let credentials = try await service.validCredentials(forceRefresh: true)

        XCTAssertEqual(credentials.accessToken, "new-access-token")
        let request = try XCTUnwrap(CodexOAuthURLProtocolStub.lastRequest())
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        let body = try XCTUnwrap(CodexOAuthURLProtocolStub.lastBodyString())
        XCTAssertTrue(body.contains("client_id=app_EMoamEEZ73f0CkXaXp7hrann"))
        XCTAssertTrue(body.contains("grant_type=refresh_token"))
        XCTAssertTrue(body.contains("refresh_token=refresh%20token/with%20symbols"))
    }

    private func makeJWT(payload: [String: Any]) throws -> String {
        let header = try base64URLJSONObject(["alg": "none", "typ": "JWT"])
        let payload = try base64URLJSONObject(payload)
        return "\(header).\(payload).signature"
    }

    private func base64URLJSONObject(_ value: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private final class CodexOAuthURLProtocolStub: URLProtocol {
    private static let lock = NSLock()
    static var responseData = Data()
    private static var capturedRequest: URLRequest?
    private static var capturedBody = Data()

    static func reset() {
        lock.lock()
        responseData = Data()
        capturedRequest = nil
        capturedBody = Data()
        lock.unlock()
    }

    static func lastRequest() -> URLRequest? {
        lock.lock()
        let request = capturedRequest
        lock.unlock()
        return request
    }

    static func lastBodyString() -> String? {
        lock.lock()
        let body = capturedBody
        lock.unlock()
        return String(data: body, encoding: .utf8)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        let data = Self.responseData
        Self.capturedRequest = request
        Self.capturedBody = Self.bodyData(from: request)
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func bodyData(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 1_024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count <= 0 {
                break
            }
            data.append(buffer, count: count)
        }
        return data
    }
}
