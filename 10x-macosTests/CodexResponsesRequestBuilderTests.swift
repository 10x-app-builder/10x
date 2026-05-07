import XCTest
@testable import TenXAppCore

final class CodexResponsesRequestBuilderTests: XCTestCase {
    func testDefaultCodexOAuthModelIsGPT55() {
        XCTAssertEqual(Config.defaultCodexOAuthModel, "gpt-5.5")
        XCTAssertTrue(Config.codexOAuthModelOptions.contains { $0.id == "gpt-5.5" })
    }

    func testResponseInputConvertsMessagesToolsAndToolResults() {
        let messages: [[String: Any]] = [
            [
                "role": "user",
                "content": "Build a timer.",
            ],
            [
                "role": "assistant",
                "content": [
                    [
                        "type": "text",
                        "text": "I will inspect the files.",
                    ],
                    [
                        "type": "tool_use",
                        "id": "call-1",
                        "name": "read_files",
                        "input": ["paths": ["App.swift"]],
                    ],
                ],
            ],
            [
                "role": "user",
                "content": [
                    [
                        "type": "tool_result",
                        "tool_use_id": "call-1",
                        "content": "file contents",
                    ],
                ],
            ],
        ]

        let input = CodexResponsesRequestBuilder.responseInput(from: messages)

        XCTAssertEqual(input.count, 4)
        XCTAssertEqual(input[0]["type"] as? String, "message")
        XCTAssertEqual(input[0]["role"] as? String, "user")
        XCTAssertEqual(input[1]["role"] as? String, "assistant")
        XCTAssertEqual(input[2]["type"] as? String, "function_call")
        XCTAssertEqual(input[2]["call_id"] as? String, "call-1")
        XCTAssertEqual(input[2]["name"] as? String, "read_files")
        XCTAssertEqual(input[3]["type"] as? String, "function_call_output")
        XCTAssertEqual(input[3]["call_id"] as? String, "call-1")
        XCTAssertEqual(input[3]["output"] as? String, "file contents")
    }

    func testResponseInputPreservesRawReasoningItems() {
        let messages: [[String: Any]] = [
            [
                "role": "assistant",
                "content": [
                    [
                        "type": "response_input_item",
                        "item": [
                            "type": "reasoning",
                            "id": "rs-1",
                            "summary": [],
                            "encrypted_content": "encrypted",
                        ],
                    ],
                    [
                        "type": "tool_use",
                        "id": "call-1",
                        "name": "write_file",
                        "input": ["path": "App.swift", "content": "Hello"],
                    ],
                ],
            ],
            [
                "role": "user",
                "content": [
                    [
                        "type": "tool_result",
                        "tool_use_id": "call-1",
                        "content": "Wrote App.swift",
                    ],
                ],
            ],
        ]

        let input = CodexResponsesRequestBuilder.responseInput(from: messages)

        XCTAssertEqual(input.count, 3)
        XCTAssertEqual(input[0]["type"] as? String, "reasoning")
        XCTAssertEqual(input[0]["id"] as? String, "rs-1")
        XCTAssertEqual(input[0]["encrypted_content"] as? String, "encrypted")
        XCTAssertEqual(input[1]["type"] as? String, "function_call")
        XCTAssertEqual(input[2]["type"] as? String, "function_call_output")
    }

    func testResponseToolsConvertAnthropicInputSchema() {
        let tools: [[String: Any]] = [
            [
                "name": "read_files",
                "description": "Read files.",
                "input_schema": [
                    "type": "object",
                    "properties": [
                        "paths": ["type": "array"],
                    ],
                ],
            ],
        ]

        let converted = CodexResponsesRequestBuilder.responseTools(from: tools)

        XCTAssertEqual(converted.count, 1)
        XCTAssertEqual(converted[0]["type"] as? String, "function")
        XCTAssertEqual(converted[0]["name"] as? String, "read_files")
        XCTAssertEqual(converted[0]["strict"] as? Bool, false)
        let parameters = converted[0]["parameters"] as? [String: Any]
        XCTAssertEqual(parameters?["type"] as? String, "object")
    }

    func testRequestBodyUsesResponsesFields() {
        let body = CodexResponsesRequestBuilder.makeBody(
            system: "System prompt",
            messages: [["role": "user", "content": "Hello"]],
            tools: [],
            requestOptions: GenerationService.RequestOptions(outputConfig: ["effort": "low"]),
            projectId: "project-1",
            sessionId: "session-1",
            billingGroupId: "billing-1",
            billingMessagePreview: "Hello"
        )

        XCTAssertEqual(body["model"] as? String, Config.codexOAuthModel)
        XCTAssertEqual(body["instructions"] as? String, "System prompt")
        XCTAssertEqual(body["tool_choice"] as? String, "auto")
        XCTAssertEqual(body["parallel_tool_calls"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["prompt_cache_key"] as? String, "billing-1:project-1:session-1")
        let reasoning = body["reasoning"] as? [String: Any]
        XCTAssertEqual(reasoning?["effort"] as? String, "low")
        XCTAssertEqual(reasoning?["summary"] as? String, "auto")
    }

    func testRequestBodyMapsForcedToolChoiceToResponsesFunctionChoice() {
        let body = CodexResponsesRequestBuilder.makeBody(
            system: "System prompt",
            messages: [["role": "user", "content": "Hello"]],
            tools: [],
            requestOptions: GenerationService.RequestOptions(
                toolChoice: [
                    "type": "tool",
                    "name": "write_file",
                ]
            ),
            projectId: nil,
            sessionId: nil,
            billingGroupId: "billing-1",
            billingMessagePreview: nil
        )

        let toolChoice = body["tool_choice"] as? [String: Any]
        XCTAssertEqual(toolChoice?["type"] as? String, "function")
        XCTAssertEqual(toolChoice?["name"] as? String, "write_file")
    }

    func testClientRecoversFunctionCallFromCompletedResponseOutput() async throws {
        let arguments = #"{"path":"App.swift","content":"Hello"}"#
        let client = makeClientReturningSSE([
            [
                "type": "response.completed",
                "response": [
                    "id": "resp-1",
                    "output": [
                        [
                            "type": "function_call",
                            "id": "fc-1",
                            "call_id": "call-1",
                            "name": "write_file",
                            "arguments": arguments,
                        ],
                    ],
                ],
            ],
        ])

        let result = try await client.streamResponse(
            system: "System prompt",
            messages: [["role": "user", "content": "Build the app."]],
            tools: [],
            requestOptions: GenerationService.RequestOptions(),
            credentials: CodexOAuthCredentials(accessToken: "token", accountID: nil, isFedRAMP: false),
            projectId: nil,
            sessionId: nil,
            billingGroupId: "billing-test",
            billingMessagePreview: nil,
            onEvent: { _ in }
        )

        XCTAssertEqual(result.toolUses.count, 1)
        XCTAssertEqual(result.toolUses.first?.id, "call-1")
        XCTAssertEqual(result.toolUses.first?.name, "write_file")
        XCTAssertEqual(result.toolUses.first?.input["path"] as? String, "App.swift")
        XCTAssertEqual(result.toolUses.first?.input["content"] as? String, "Hello")
    }

    func testClientCarriesReasoningItemsFromCompletedOutput() async throws {
        let client = makeClientReturningSSE([
            [
                "type": "response.completed",
                "response": [
                    "id": "resp-1",
                    "output": [
                        [
                            "type": "reasoning",
                            "id": "rs-1",
                            "summary": [],
                            "encrypted_content": "encrypted",
                        ],
                        [
                            "type": "function_call",
                            "id": "fc-1",
                            "call_id": "call-1",
                            "name": "write_file",
                            "arguments": #"{"path":"App.swift","content":"Hello"}"#,
                        ],
                    ],
                ],
            ],
        ])

        let result = try await client.streamResponse(
            system: "System prompt",
            messages: [["role": "user", "content": "Build the app."]],
            tools: [],
            requestOptions: GenerationService.RequestOptions(),
            credentials: CodexOAuthCredentials(accessToken: "token", accountID: nil, isFedRAMP: false),
            projectId: nil,
            sessionId: nil,
            billingGroupId: "billing-test",
            billingMessagePreview: nil,
            onEvent: { _ in }
        )

        XCTAssertEqual(result.responseInputItems.count, 1)
        XCTAssertEqual(result.responseInputItems.first?["type"] as? String, "reasoning")
        XCTAssertEqual(result.responseInputItems.first?["encrypted_content"] as? String, "encrypted")
        XCTAssertEqual(result.toolUses.count, 1)
    }

    func testClientRequestsIdentityEncodingForSSE() async throws {
        let client = makeClientReturningSSE([
            [
                "type": "response.completed",
                "response": [
                    "id": "resp-1",
                    "output": [],
                ],
            ],
        ])

        _ = try await client.streamResponse(
            system: "System prompt",
            messages: [["role": "user", "content": "Hello"]],
            tools: [],
            requestOptions: GenerationService.RequestOptions(),
            credentials: CodexOAuthCredentials(accessToken: "token", accountID: nil, isFedRAMP: false),
            projectId: nil,
            sessionId: nil,
            billingGroupId: "billing-test",
            billingMessagePreview: nil,
            onEvent: { _ in }
        )

        let request = try XCTUnwrap(CodexResponsesURLProtocolStub.lastRequest())
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    }

    private func makeClientReturningSSE(_ events: [[String: Any]]) -> CodexResponsesClient {
        CodexResponsesURLProtocolStub.reset()
        CodexResponsesURLProtocolStub.responseData = Self.sseData(events)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CodexResponsesURLProtocolStub.self]
        return CodexResponsesClient(
            baseURLString: "https://example.test/codex",
            session: URLSession(configuration: configuration)
        )
    }

    private static func sseData(_ events: [[String: Any]]) -> Data {
        let body = events.map { event -> String in
            let data = try! JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
            let json = String(data: data, encoding: .utf8)!
            return "data: \(json)\n\n"
        }.joined()
        return Data(body.utf8)
    }
}

private final class CodexResponsesURLProtocolStub: URLProtocol {
    private static let lock = NSLock()
    static var responseData = Data()
    private static var capturedRequest: URLRequest?

    static func reset() {
        lock.lock()
        responseData = Data()
        capturedRequest = nil
        lock.unlock()
    }

    static func lastRequest() -> URLRequest? {
        lock.lock()
        let request = capturedRequest
        lock.unlock()
        return request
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
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
