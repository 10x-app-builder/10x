import Foundation

enum BuilderGenerationRequestType {
    case neutral
    case plan
    case build
    case liveSetup
}

struct BuilderModeSwitchDecision {
    let mode: ProjectMode
    let detail: String
}

enum BuilderGenerationRequestPlanner {
    static func validateDraft(
        text: String,
        attachments: [BuilderMessageAttachment],
        maxInlineTextAttachmentTokens: Int
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            return "Add a message or attach a file."
        }

        if let secretWarning = ProjectEnvironmentSecurity.secretPasteWarning(in: trimmed) {
            return secretWarning
        }

        let inlineTextTokens = attachments.reduce(0) { partial, attachment in
            partial + (attachment.kind == .text ? attachment.approximateContextTokens : 0)
        }
        if inlineTextTokens > maxInlineTextAttachmentTokens {
            return "These text/code files are within the 5 MB attachment limit but too large to fit in Claude's current context window. Use smaller text files or upload a PDF/image instead."
        }

        return nil
    }

    static func classifyGenerationRequest(
        requestText: String,
        isBuildFix: Bool,
        messageAction: BuilderMessageAction? = nil
    ) -> BuilderGenerationRequestType {
        let trimmed = requestText.trimmingCharacters(in: .whitespacesAndNewlines)
        if isBuildFix || messageAction == .executePlan {
            return .build
        }
        if isExplicitLiveSetupRequest(trimmed) {
            return .liveSetup
        }
        if isPlanningRequest(trimmed) {
            return .plan
        }
        return .neutral
    }

    static func explicitModeSwitch(
        for messageAction: BuilderMessageAction?,
        currentMode: ProjectMode
    ) -> BuilderModeSwitchDecision? {
        guard messageAction == .executePlan, currentMode != .build else {
            return nil
        }

        return BuilderModeSwitchDecision(
            mode: .build,
            detail: "Start Building was selected, so the project is continuing in build mode."
        )
    }

    static func toolsForGeneration(
        requestType: BuilderGenerationRequestType,
        mode: ProjectMode,
        integrationAvailability: BuilderIntegrationToolAvailability = .none
    ) -> [[String: Any]] {
        _ = requestType
        return BuilderToolDefinitions.tools(
            for: mode,
            integrationAvailability: integrationAvailability
        )
    }

    static func requestOptionsForGeneration(
        requestType: BuilderGenerationRequestType,
        forcedFirstToolName: String? = nil
    ) -> GenerationService.RequestOptions {
        var effort: String
        switch requestType {
        case .neutral:
            effort = "low"
        case .plan:
            effort = "low"
        case .build:
            effort = "medium"
        case .liveSetup:
            effort = "medium"
        }

        let toolChoice = forcedFirstToolName
            .flatMap(toolChoice(named:))
            ?? toolChoiceForGeneration(requestType: requestType)
        if forcedFirstToolName != nil, effort == "low" {
            effort = "medium"
        }

        return GenerationService.RequestOptions(
            toolChoice: toolChoice,
            thinking: toolChoice == nil ? ["type": "adaptive"] : nil,
            outputConfig: ["effort": effort],
            cacheControl: ["type": "ephemeral"]
        )
    }

    static func implicitBuildContinuationInstruction(
        requestText: String,
        mode: ProjectMode,
        hasFileTree: Bool,
        hasProjectStatus: Bool
    ) -> String? {
        guard mode == .build, !hasFileTree else { return nil }

        let normalized = normalizedContinuationCommand(requestText)
        let bareContinuationCommands: Set<String> = [
            "begin",
            "build",
            "build it",
            "continue",
            "do it",
            "go",
            "make it",
            "start",
            "start building",
            "yes",
            "yep",
        ]
        let isBareContinuation = bareContinuationCommands.contains(normalized)

        let projectStatusNote = hasProjectStatus
            ? "Use the saved project status when it is relevant."
            : "There is no saved plan or milestone checklist yet, so infer the first implementation pass from the latest substantive user brief."
        let requestNote = isBareContinuation
            ? "The visible user message is a short continuation command: \"\(requestText)\"."
            : "The visible user message is: \"\(requestText)\"."

        return """
        \(requestNote)
        Treat it as approval to start building the native iOS app described in the latest substantive user brief in this conversation.
        This workspace has no generated files yet. \(projectStatusNote)
        Create the initial polished SwiftUI MVP now using file tools. Start with the minimum complete project files, use mock/demo data when live dependencies are not configured, and do not return a reasoning-only response.
        If you cannot safely create files, return visible text explaining the blocker.
        """
    }

    static func shouldSuppressIntermediateAssistantText(
        requestType: BuilderGenerationRequestType,
        mode: ProjectMode,
        hasFileTree: Bool
    ) -> Bool {
        _ = requestType
        _ = mode
        _ = hasFileTree
        return false
    }

    static func billingMessagePreview(from text: String) -> String? {
        let trimmed = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let collapsed = trimmed.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return String(collapsed.prefix(140))
    }

    static func isConnectionFailureMessage(_ message: String) -> Bool {
        matches(
            message,
            patterns: [
                #"\btimed?\s*out\b"#,
                #"\binterrupt(ed|ion)?\b"#,
                #"\bnetwork\b"#,
                #"\bconnection\b"#,
                #"\bstream\s+closed\b"#,
                #"\brequest\s+cancel(l)?ed\b"#,
            ]
        )
    }

    private static func matches(_ text: String, patterns: [String]) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let searchRange = NSRange(trimmed.startIndex..., in: trimmed)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            if regex.firstMatch(in: trimmed, options: [], range: searchRange) != nil {
                return true
            }
        }

        return false
    }

    private static func normalizedContinuationCommand(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let collapsed = trimmed.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        )
        return collapsed.lowercased()
    }

    private nonisolated static func toolChoiceForGeneration(
        requestType: BuilderGenerationRequestType
    ) -> [String: Any]? {
        switch requestType {
        case .liveSetup:
            return toolChoice(named: "update_project_dependencies")
        case .neutral, .plan, .build:
            return nil
        }
    }

    private nonisolated static func toolChoice(named name: String) -> [String: Any]? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return [
            "type": "tool",
            "name": trimmed,
        ]
    }

    private static func isPlanningRequest(_ text: String) -> Bool {
        matches(
            text,
            patterns: [
                #"\bproject\s+plan\b"#,
                #"\broadmap\b"#,
                #"\bplan\s+out\b"#,
                #"\bbrainstorm\b"#,
                #"\bresearch\b"#,
            ]
        )
    }

    private static func isExplicitLiveSetupRequest(_ text: String) -> Bool {
        let mentionsIntegration = matches(
            text,
            patterns: [
                #"\bsupabase\b"#,
                #"\bsuperwall\b"#,
                #"\bauth(?:entication)?\b"#,
                #"\bgoogle\s+sign[\s-]?in\b"#,
                #"\bapple\s+sign[\s-]?in\b"#,
                #"\bmagic\s+link\b"#,
                #"\bemail\s+confirmation\b"#,
                #"\bbackend\b"#,
                #"\bedge\s+function(?:s)?\b"#,
                #"\bpaywall(?:s)?\b"#,
                #"\bsubscription(?:s)?\b"#,
            ]
        )
        guard mentionsIntegration else { return false }

        return matches(
            text,
            patterns: [
                #"\breal\b"#,
                #"\blive\b"#,
                #"\bproduction\b"#,
                #"\bwire(?:d|ing)?(?:\s+in|\s+up)?\b"#,
                #"\bhook(?:ed|ing)?\s+up\b"#,
                #"\bset\s*up\b"#,
                #"\bconnect\b"#,
                #"\bimplement\b"#,
                #"\bworking\b"#,
            ]
        )
    }
}
