import Foundation

enum CodexResponsesError: LocalizedError {
    case invalidURL
    case invalidRequest
    case invalidResponse
    case unauthorized
    case apiError(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Codex Responses URL."
        case .invalidRequest:
            return "Invalid Codex Responses request."
        case .invalidResponse:
            return "Invalid Codex Responses response."
        case .unauthorized:
            return "Codex OAuth session expired. Run `codex login` again."
        case .apiError(let message):
            return message
        }
    }
}

actor CodexResponsesClient {
    private let baseURL: URL
    private let session: URLSession

    init(baseURLString: String = Config.codexResponsesBaseURL, session: URLSession? = nil) {
        self.baseURL = URL(string: baseURLString) ?? URL(string: "https://chatgpt.com/backend-api/codex")!
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 900
            configuration.timeoutIntervalForResource = 1800
            self.session = URLSession(configuration: configuration)
        }
    }

    func streamResponse(
        system: String,
        messages: [[String: Any]],
        tools: [[String: Any]],
        requestOptions: GenerationService.RequestOptions,
        credentials: CodexOAuthCredentials,
        projectId: String?,
        sessionId: String?,
        billingGroupId: String,
        billingMessagePreview: String?,
        onEvent: @MainActor @Sendable @escaping (GenerationEvent) async -> Void
    ) async throws -> GenerationService.StreamResult {
        let body = CodexResponsesRequestBuilder.makeBody(
            system: system,
            messages: messages,
            tools: tools,
            requestOptions: requestOptions,
            projectId: projectId,
            sessionId: sessionId,
            billingGroupId: billingGroupId,
            billingMessagePreview: billingMessagePreview
        )
        guard JSONSerialization.isValidJSONObject(body) else {
            throw CodexResponsesError.invalidRequest
        }
        CodexResponsesDebugLog.log(
            "request model=\(String(describing: body["model"])) tool_choice=\(CodexResponsesDebugLog.compactJSONString(body["tool_choice"] ?? "")) input_count=\((body["input"] as? [[String: Any]])?.count ?? -1) tool_count=\((body["tools"] as? [[String: Any]])?.count ?? -1) has_write_file=\(((body["tools"] as? [[String: Any]]) ?? []).contains { ($0["name"] as? String) == "write_file" }) billing=\(billingGroupId)"
        )

        let url = baseURL.appendingPathComponent("responses")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("10x-macos/\(Config.appVersion) (\(Config.appBuild))", forHTTPHeaderField: "User-Agent")
        credentials.apply(to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw CodexResponsesError.apiError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw CodexResponsesError.invalidResponse
        }
        CodexResponsesDebugLog.log(
            "http status=\(httpResponse.statusCode) content_type=\(httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "nil") encoding=\(httpResponse.value(forHTTPHeaderField: "Content-Encoding") ?? "nil") billing=\(billingGroupId)"
        )
        if httpResponse.statusCode == 401 {
            throw CodexResponsesError.unauthorized
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            let body = try await Self.readResponseBodyText(bytes)
            throw CodexResponsesError.apiError(Self.errorMessage(from: body))
        }

        await onEvent(.status(.workingThroughRequest))
        return try await parseSSE(bytes: bytes, billingGroupId: billingGroupId, onEvent: onEvent)
    }

    private func parseSSE(
        bytes: URLSession.AsyncBytes,
        billingGroupId: String,
        onEvent: @MainActor @Sendable @escaping (GenerationEvent) async -> Void
    ) async throws -> GenerationService.StreamResult {
        var result = GenerationService.StreamResult()
        var dataLines: [String] = []
        var sawTextDelta = false
        var eventCounts: [String: Int] = [:]
        var pendingToolCallsByItemID: [String: PendingToolCall] = [:]
        var itemIDByOutputIndex: [Int: String] = [:]
        var appendedToolCallIDs = Set<String>()
        var responseInputItemIndexesByID: [String: Int] = [:]

        func appendPendingToolCall(_ pending: PendingToolCall) async {
            guard !appendedToolCallIDs.contains(pending.callID) else { return }
            let input = Self.dictionary(fromJSONString: pending.arguments) ?? [:]
            await onEvent(.status(BuilderToolPresentation.generationStatus(name: pending.name, input: input)))
            result.toolUses.append(GenerationService.ToolUse(
                id: pending.callID,
                name: pending.name,
                input: input
            ))
            appendedToolCallIDs.insert(pending.callID)
        }

        func storePendingToolCall(from item: [String: Any], outputIndex: Int?) {
            guard let pending = Self.pendingToolCall(from: item, outputIndex: outputIndex) else { return }
            pendingToolCallsByItemID[pending.itemID] = pending
            if let outputIndex {
                itemIDByOutputIndex[outputIndex] = pending.itemID
            }
        }

        func appendResponseInputItem(_ item: [String: Any]) {
            guard Self.isReasoningItem(item),
                  JSONSerialization.isValidJSONObject(item) else {
                return
            }
            let itemID = Self.nonEmptyString(item["id"]) ?? Self.stableFingerprint(for: item)
            if let existingIndex = responseInputItemIndexesByID[itemID] {
                let existing = result.responseInputItems[existingIndex]
                if Self.nonEmptyString(existing["encrypted_content"]) == nil,
                   Self.nonEmptyString(item["encrypted_content"]) != nil {
                    result.responseInputItems[existingIndex] = item
                }
                return
            }
            result.responseInputItems.append(item)
            responseInputItemIndexesByID[itemID] = result.responseInputItems.count - 1
        }

        func updatePendingToolCall(
            itemID: String?,
            outputIndex: Int?,
            replaceArguments: String? = nil,
            appendArgumentsDelta: String? = nil
        ) {
            let resolvedItemID = itemID
                ?? outputIndex.flatMap { itemIDByOutputIndex[$0] }
            guard let resolvedItemID,
                  var pending = pendingToolCallsByItemID[resolvedItemID] else {
                return
            }
            if let replaceArguments {
                pending.arguments = replaceArguments
            }
            if let appendArgumentsDelta {
                pending.arguments += appendArgumentsDelta
            }
            pendingToolCallsByItemID[resolvedItemID] = pending
        }

        func processPayload(_ payload: String) async throws {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]" else { return }
            guard let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["type"] as? String else {
                return
            }
            eventCounts[type, default: 0] += 1

            switch type {
            case "response.output_text.delta":
                if let delta = Self.nonEmptyString(json["delta"]) {
                    sawTextDelta = true
                    result.text += delta
                    await onEvent(.content(delta: delta))
                }

            case "response.output_item.added":
                guard let item = json["item"] as? [String: Any] else { return }
                CodexResponsesDebugLog.log(
                    "event output_item.added item_type=\(item["type"] as? String ?? "nil") name=\(item["name"] as? String ?? "nil") call_id=\(item["call_id"] as? String ?? "nil") billing=\(billingGroupId)"
                )
                storePendingToolCall(from: item, outputIndex: json["output_index"] as? Int)

            case "response.function_call_arguments.delta":
                updatePendingToolCall(
                    itemID: Self.nonEmptyString(json["item_id"]),
                    outputIndex: json["output_index"] as? Int,
                    appendArgumentsDelta: Self.nonEmptyString(json["delta"])
                )

            case "response.custom_tool_call_input.delta":
                updatePendingToolCall(
                    itemID: Self.nonEmptyString(json["item_id"]),
                    outputIndex: json["output_index"] as? Int,
                    appendArgumentsDelta: Self.nonEmptyString(json["delta"])
                )

            case "response.function_call_arguments.done":
                CodexResponsesDebugLog.log(
                    "event function_call_arguments.done item_id=\(Self.nonEmptyString(json["item_id"]) ?? "nil") output_index=\(String(describing: json["output_index"])) arg_chars=\((Self.nonEmptyString(json["arguments"]) ?? "").count) billing=\(billingGroupId)"
                )
                updatePendingToolCall(
                    itemID: Self.nonEmptyString(json["item_id"]),
                    outputIndex: json["output_index"] as? Int,
                    replaceArguments: Self.nonEmptyString(json["arguments"]) ?? ""
                )
                let resolvedItemID = Self.nonEmptyString(json["item_id"])
                    ?? (json["output_index"] as? Int).flatMap { itemIDByOutputIndex[$0] }
                if let resolvedItemID,
                   let pending = pendingToolCallsByItemID[resolvedItemID] {
                    await appendPendingToolCall(pending)
                }

            case "response.output_item.done":
                guard let item = json["item"] as? [String: Any] else { return }
                CodexResponsesDebugLog.log(
                    "event output_item.done item_type=\(item["type"] as? String ?? "nil") name=\(item["name"] as? String ?? "nil") call_id=\(item["call_id"] as? String ?? "nil") arg_chars=\((Self.nonEmptyString(item["arguments"]) ?? "").count) billing=\(billingGroupId)"
                )
                if Self.isReasoningItem(item) {
                    appendResponseInputItem(item)
                    return
                }
                if let pending = Self.pendingToolCall(from: item, outputIndex: json["output_index"] as? Int) {
                    pendingToolCallsByItemID[pending.itemID] = pending
                    await appendPendingToolCall(pending)
                    pendingToolCallsByItemID.removeValue(forKey: pending.itemID)
                    return
                }
                try await processOutputItem(item, result: &result, sawTextDelta: sawTextDelta, onEvent: onEvent)

            case "response.completed":
                guard let response = json["response"] as? [String: Any] else { return }
                let outputItems = response["output"] as? [[String: Any]] ?? []
                CodexResponsesDebugLog.log(
                    "event completed output_count=\(outputItems.count) billing=\(billingGroupId)"
                )
                for (index, item) in outputItems.enumerated() {
                    if Self.isReasoningItem(item) {
                        appendResponseInputItem(item)
                    } else if let pending = Self.pendingToolCall(from: item, outputIndex: index) {
                        pendingToolCallsByItemID[pending.itemID] = pending
                        await appendPendingToolCall(pending)
                        pendingToolCallsByItemID.removeValue(forKey: pending.itemID)
                    } else {
                        try await processOutputItem(item, result: &result, sawTextDelta: sawTextDelta, onEvent: onEvent)
                    }
                }

            case "response.incomplete":
                throw CodexResponsesError.apiError(Self.responseFailureMessage(from: json))

            case "response.failed":
                throw CodexResponsesError.apiError(Self.responseFailureMessage(from: json))

            case "error":
                throw CodexResponsesError.apiError(Self.responseFailureMessage(from: json))

            default:
                break
            }
        }

        var lineBuffer = Data()
        var rawPrefix = Data()
        var totalBytes = 0

        func processLine(_ lineData: Data) async throws {
            if Task.isCancelled { return }
            var normalizedData = lineData
            while normalizedData.last == 13 {
                normalizedData.removeLast()
            }
            let line = String(data: normalizedData, encoding: .utf8) ?? ""
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.isEmpty {
                if !dataLines.isEmpty {
                    try await processPayload(dataLines.joined(separator: "\n"))
                    dataLines.removeAll(keepingCapacity: true)
                }
                return
            }
            if trimmedLine.hasPrefix("data:") {
                let dataStart = trimmedLine.index(trimmedLine.startIndex, offsetBy: 5)
                dataLines.append(String(trimmedLine[dataStart...]).trimmingCharacters(in: .whitespaces))
            } else if trimmedLine.hasPrefix("{"), dataLines.isEmpty {
                try await processPayload(trimmedLine)
            }
        }

        for try await byte in bytes {
            if Task.isCancelled { break }
            totalBytes += 1
            if rawPrefix.count < 4_096 {
                rawPrefix.append(byte)
            }
            if byte == 10 {
                try await processLine(lineBuffer)
                lineBuffer.removeAll(keepingCapacity: true)
            } else {
                lineBuffer.append(byte)
            }
        }

        if !lineBuffer.isEmpty {
            try await processLine(lineBuffer)
        }
        if !dataLines.isEmpty {
            try await processPayload(dataLines.joined(separator: "\n"))
        }

        for pending in pendingToolCallsByItemID.values {
            await appendPendingToolCall(pending)
        }

        let eventSummary = eventCounts
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        let toolSummary = result.toolUses
            .map { "\($0.name):\($0.id)" }
            .joined(separator: ",")
        CodexResponsesDebugLog.log(
            "result bytes=\(totalBytes) text_chars=\(result.text.count) tool_count=\(result.toolUses.count) tools=[\(toolSummary)] events=[\(eventSummary)] billing=\(billingGroupId)"
        )
        if eventCounts.isEmpty {
            CodexResponsesDebugLog.log(
                "empty_events bytes=\(totalBytes) prefix=\(Self.debugPreview(from: rawPrefix)) billing=\(billingGroupId)"
            )
        }
        return result
    }

    private struct PendingToolCall {
        let itemID: String
        let callID: String
        let name: String
        var arguments: String
    }

    private static func pendingToolCall(
        from item: [String: Any],
        outputIndex: Int?
    ) -> PendingToolCall? {
        guard let itemType = item["type"] as? String,
              itemType == "function_call" || itemType == "custom_tool_call" else {
            return nil
        }
        let fallbackID = outputIndex.map { "output-\($0)" } ?? UUID().uuidString
        let itemID = nonEmptyString(item["id"]) ?? fallbackID
        let callID = nonEmptyString(item["call_id"]) ?? itemID
        let name = nonEmptyString(item["name"]) ?? "unknown_tool"
        let arguments = nonEmptyString(item["arguments"])
            ?? nonEmptyString(item["input"])
            ?? ""
        return PendingToolCall(
            itemID: itemID,
            callID: callID,
            name: name,
            arguments: arguments
        )
    }

    private func processOutputItem(
        _ item: [String: Any],
        result: inout GenerationService.StreamResult,
        sawTextDelta: Bool,
        onEvent: @MainActor @Sendable @escaping (GenerationEvent) async -> Void
    ) async throws {
        guard let itemType = item["type"] as? String else { return }

        switch itemType {
        case "message":
            guard !sawTextDelta else { return }
            let text = Self.outputText(from: item)
            guard !text.isEmpty else { return }
            result.text += text
            await onEvent(.content(delta: text))

        case "function_call":
            let name = Self.nonEmptyString(item["name"]) ?? "unknown_tool"
            let callID = Self.nonEmptyString(item["call_id"])
                ?? Self.nonEmptyString(item["id"])
                ?? UUID().uuidString
            let arguments = Self.nonEmptyString(item["arguments"]) ?? "{}"
            let input = Self.dictionary(fromJSONString: arguments) ?? [:]
            await onEvent(.status(BuilderToolPresentation.generationStatus(name: name, input: input)))
            result.toolUses.append(GenerationService.ToolUse(id: callID, name: name, input: input))

        case "custom_tool_call":
            let name = Self.nonEmptyString(item["name"]) ?? "custom_tool"
            let callID = Self.nonEmptyString(item["call_id"])
                ?? Self.nonEmptyString(item["id"])
                ?? UUID().uuidString
            let rawInput = Self.nonEmptyString(item["input"]) ?? "{}"
            let input = Self.dictionary(fromJSONString: rawInput) ?? ["input": rawInput]
            await onEvent(.status(BuilderToolPresentation.generationStatus(name: name, input: input)))
            result.toolUses.append(GenerationService.ToolUse(id: callID, name: name, input: input))

        default:
            break
        }
    }

    private static func outputText(from item: [String: Any]) -> String {
        guard let content = item["content"] as? [[String: Any]] else { return "" }
        return content.compactMap { block in
            guard let type = block["type"] as? String,
                  type == "output_text" || type == "text",
                  let text = block["text"] as? String else {
                return nil
            }
            return text
        }.joined()
    }

    private static func dictionary(fromJSONString value: String) -> [String: Any]? {
        guard let data = value.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    private static func isReasoningItem(_ item: [String: Any]) -> Bool {
        nonEmptyString(item["type"]) == "reasoning"
    }

    private static func stableFingerprint(for item: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(item),
              let data = try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]) else {
            return UUID().uuidString
        }
        return data.base64EncodedString()
    }

    private static func responseFailureMessage(from json: [String: Any]) -> String {
        if let response = json["response"] as? [String: Any],
           let error = response["error"] as? [String: Any],
           let message = nonEmptyString(error["message"]) {
            return message
        }
        if let response = json["response"] as? [String: Any],
           let details = response["incomplete_details"] as? [String: Any],
           let reason = nonEmptyString(details["reason"]) {
            return "Incomplete response returned, reason: \(reason)"
        }
        if let error = json["error"] as? [String: Any],
           let message = nonEmptyString(error["message"]) {
            return message
        }
        if let message = nonEmptyString(json["message"]) {
            return message
        }
        if let detail = nonEmptyString(json["detail"]) {
            return detail
        }
        return "Codex Responses request failed."
    }

    private static func errorMessage(from body: String) -> String {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Codex Responses request failed."
                : body
        }
        return responseFailureMessage(from: json)
    }

    private static func readResponseBodyText(_ bytes: URLSession.AsyncBytes) async throws -> String {
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= 1_000_000 {
                break
            }
        }
        return debugPreview(from: data)
    }

    private static func debugPreview(from data: Data) -> String {
        guard !data.isEmpty else { return "" }
        if let string = String(data: data, encoding: .utf8) {
            return String(string.prefix(4_000))
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
        }
        return data.prefix(512)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum CodexResponsesRequestBuilder {
    static func makeBody(
        system: String,
        messages: [[String: Any]],
        tools: [[String: Any]],
        requestOptions: GenerationService.RequestOptions,
        projectId: String?,
        sessionId: String?,
        billingGroupId: String,
        billingMessagePreview: String?
    ) -> [String: Any] {
        var body: [String: Any] = [
            "model": Config.codexOAuthModel,
            "instructions": system,
            "input": responseInput(from: messages),
            "tools": responseTools(from: tools),
            "tool_choice": responseToolChoice(from: requestOptions.toolChoice),
            "parallel_tool_calls": false,
            "store": false,
            "stream": true,
            "include": [],
            "prompt_cache_key": promptCacheKey(
                billingGroupId: billingGroupId,
                projectId: projectId,
                sessionId: sessionId
            ),
        ]

        if let reasoning = reasoning(from: requestOptions) {
            body["reasoning"] = reasoning
            body["include"] = ["reasoning.encrypted_content"]
        }

        var metadata: [String: String] = [
            "tenx_billing_group_id": billingGroupId,
        ]
        if let projectId, !projectId.isEmpty {
            metadata["tenx_project_id"] = projectId
        }
        if let sessionId, !sessionId.isEmpty {
            metadata["tenx_session_id"] = sessionId
        }
        if let billingMessagePreview, !billingMessagePreview.isEmpty {
            metadata["tenx_message_preview"] = String(billingMessagePreview.prefix(140))
        }
        body["client_metadata"] = metadata

        return body
    }

    static func responseInput(from messages: [[String: Any]]) -> [[String: Any]] {
        var input: [[String: Any]] = []

        for message in messages {
            let role = (message["role"] as? String) ?? "user"
            let content = message["content"]

            if let text = content as? String {
                appendMessage(text, role: role, to: &input)
            } else if let blocks = content as? [[String: Any]] {
                appendBlocks(blocks, role: role, to: &input)
            } else if let content {
                appendMessage(compactJSONString(content), role: role, to: &input)
            }
        }

        return input
    }

    static func responseTools(from tools: [[String: Any]]) -> [[String: Any]] {
        tools.compactMap { tool in
            guard let name = nonEmptyString(tool["name"]) else { return nil }
            let parameters = (tool["input_schema"] as? [String: Any])
                ?? (tool["parameters"] as? [String: Any])
                ?? [
                    "type": "object",
                    "properties": [:],
                ]

            return [
                "type": "function",
                "name": name,
                "description": nonEmptyString(tool["description"]) ?? "",
                "strict": false,
                "parameters": parameters,
            ]
        }
    }

    static func responseToolChoice(from toolChoice: [String: Any]?) -> Any {
        guard let toolChoice else { return "auto" }

        if let type = nonEmptyString(toolChoice["type"])?.lowercased() {
            switch type {
            case "auto", "none", "required":
                return type

            case "tool", "function":
                if let name = nonEmptyString(toolChoice["name"]) {
                    return [
                        "type": "function",
                        "name": name,
                    ]
                }

            default:
                break
            }
        }

        return "auto"
    }

    private static func appendBlocks(
        _ blocks: [[String: Any]],
        role: String,
        to input: inout [[String: Any]]
    ) {
        var pendingText: [String] = []

        func flushText() {
            let text = pendingText
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
            pendingText.removeAll(keepingCapacity: true)
            appendMessage(text, role: role, to: &input)
        }

        for block in blocks {
            let type = block["type"] as? String
            switch type {
            case "text":
                if let text = block["text"] as? String {
                    pendingText.append(text)
                }

            case "tool_use":
                flushText()
                let callID = nonEmptyString(block["id"]) ?? UUID().uuidString
                let name = nonEmptyString(block["name"]) ?? "unknown_tool"
                let arguments = jsonString(block["input"] ?? [:])
                input.append([
                    "type": "function_call",
                    "call_id": callID,
                    "name": name,
                    "arguments": arguments,
                ])

            case "tool_result":
                flushText()
                let callID = nonEmptyString(block["tool_use_id"]) ?? UUID().uuidString
                input.append([
                    "type": "function_call_output",
                    "call_id": callID,
                    "output": toolResultOutput(from: block["content"]),
                ])

            case "response_input_item":
                flushText()
                if let item = block["item"] as? [String: Any],
                   JSONSerialization.isValidJSONObject(item) {
                    input.append(item)
                }

            case "image":
                flushText()
                if let contentItem = imageContentItem(from: block), role != "assistant" {
                    input.append([
                        "type": "message",
                        "role": "user",
                        "content": [contentItem],
                    ])
                } else {
                    pendingText.append("[Image attachment omitted in Codex OAuth generation.]")
                }

            default:
                pendingText.append(compactJSONString(block))
            }
        }

        flushText()
    }

    private static func imageContentItem(from block: [String: Any]) -> [String: Any]? {
        guard let source = block["source"] as? [String: Any],
              let mediaType = nonEmptyString(source["media_type"]),
              let data = nonEmptyString(source["data"]) else {
            return nil
        }
        return [
            "type": "input_image",
            "image_url": "data:\(mediaType);base64,\(data)",
        ]
    }

    private static func appendMessage(_ text: String, role: String, to input: inout [[String: Any]]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalizedRole = role == "assistant" ? "assistant" : "user"
        let contentType = normalizedRole == "assistant" ? "output_text" : "input_text"
        input.append([
            "type": "message",
            "role": normalizedRole,
            "content": [[
                "type": contentType,
                "text": trimmed,
            ]],
        ])
    }

    private static func toolResultOutput(from value: Any?) -> String {
        if let text = value as? String {
            return text
        }
        if let blocks = value as? [[String: Any]] {
            let text = blocks.compactMap { block -> String? in
                guard let type = block["type"] as? String,
                      type == "text",
                      let text = block["text"] as? String else {
                    return nil
                }
                return text
            }.joined(separator: "\n\n")
            if !text.isEmpty {
                return text
            }
        }
        guard let value else { return "" }
        return compactJSONString(value)
    }

    private static func reasoning(from requestOptions: GenerationService.RequestOptions) -> [String: Any]? {
        guard let outputConfig = requestOptions.outputConfig,
              let effort = nonEmptyString(outputConfig["effort"]) else {
            return nil
        }
        return [
            "effort": effort,
            "summary": "auto",
        ]
    }

    private static func promptCacheKey(
        billingGroupId: String,
        projectId: String?,
        sessionId: String?
    ) -> String {
        [
            billingGroupId,
            projectId,
            sessionId,
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ":")
    }

    private static func jsonString(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private static func compactJSONString(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return string
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private enum CodexResponsesDebugLog {
    static func compactJSONString(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return string
    }

    static func log(_ message: String) {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library")
            .appendingPathComponent("Developer")
            .appendingPathComponent("TenXApp")
        let url = directory.appendingPathComponent("codex-responses-debug.log")
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url, options: [.atomic])
        }
    }
}
