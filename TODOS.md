# TODOs

## Claude Code CLI Provider

- Integrate Claude Code as a generation provider through the supported CLI / Agent SDK path, using `claude -p` for non-interactive runs and `--bare` for deterministic scripted calls.
- Use Anthropic-supported authentication for automated usage. In bare mode, provide auth through `ANTHROPIC_API_KEY` or `apiKeyHelper` settings rather than reusing local interactive OAuth/session state.
- Preserve the 10x tool-loop contract: stream visible progress, surface tool calls in the UI, preserve local file writes, handle approvals, and keep provider-specific state isolated from the Claude proxy and Codex OAuth paths.
- References:
  - https://code.claude.com/docs/en/headless
  - https://code.claude.com/docs/en/cli-reference

## Native Coding Model Selector

- Add a native model/provider selector directly in the coding interface, not only Settings, so each coding thread can choose between available providers before sending a prompt.
- Include provider, model, reasoning level, and supervision/approval mode in one compact control surface, inspired by T3 Code's coding-panel selector.
- Preserve project context and thread history when switching providers where technically safe; when provider state cannot be translated, show a clear handoff warning before continuing.
- Reference:
  - https://betterstack.com/community/guides/ai/t3-code/
