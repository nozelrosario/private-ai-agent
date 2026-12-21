# GitHub Issue #38 EGM Review Decisions & Architectural Notes

> **Issue:** [#38](https://github.com/nozelrosario/private-ai-agent/issues/38)  
> **Plan:** [ISSUE_38_MCP_CLIENT_PLAN.md](./ISSUE_38_MCP_CLIENT_PLAN.md)  
> **Review Protocol:** 5-Stage Elephant-Goldfish Model (`/egm-review` + `/egm-resolve`)

This note preserves the high-signal architectural decisions, activation/deactivation and authentication evaluations, codebase constraints, and explicitly rejected proposals from the Issue #38 design review.

---

## 1. Activation, Deactivation & Scoping Decisions

| Decision | Why It Was Chosen | What It Prevents |
|---|---|---|
| **Default `mcp_enabled = false` & `mcp_allow_background = false`** | Mirrors `SnapshotSettingsService` (`SnapshotCaptureMode.off`) and `HardwareSettingsService` (`allowBackground*` controls). | Prevents injecting MCP prompt tokens, opening network connections, or exposing external capabilities in background routines until explicitly enabled. |
| **Replace `null`/`[]` list fallback with `McpPersonaScopeMode` (`inheritGlobal \| custom \| none`)** | Original `null/empty respects exposeGlobally` left no way for restricted personas to opt out of global servers. | Enables strict personas (e.g., finance/messaging) to set `none` while preserving `inheritGlobal` and `custom` scoping. |
| **Split `(interactivePolicy, allowInBackground)` from a 3-way dropdown** | Combining `Auto-Allow`, `Ask Human`, and `Block in Background Routines` in one dropdown prevented setting `Ask Human` interactively while blocking unattended background runs. | Eliminates ambiguous foreground behavior and clarifies background routine checks. |
| **Lazy per-run HTTP connections + `McpCancelToken` socket close + `OverlayApp` `forceReload`** | `TaskExecutor._raceWithCancel()` (`lib/services/task_executor.dart`) does not abort sockets, and `lib/overlay_main.dart` runs in a separate Dart isolate. | Prevents Android Doze battery drain from idle SSE sockets, terminates hung calls on cancel/disable, and keeps overlay state synchronized. |
| **Dispatch-time persona + policy re-check inside `AgentToolRegistry.executeTool`** | `AgentToolRegistry.executeTool()` previously lacked `AgentPersona? persona` and `ActionHandler.execute()` did not pass it. | Blocks prompt-injected or stale `mcp__*` invocations and mid-run disabled servers at dispatch time. |

---

## 2. Authentication & Credential Protection Decisions (vs. Current MCP Trends)

| Decision | Why It Was Chosen | What It Prevents / Enables |
|---|---|---|
| **Pluggable `McpAuthProvider` interface (`StaticMcpAuthProvider` in V1)** | Supports `none`, `bearer`, `basic`, `apiKey` (header), and `customHeaders` (with secret vs. non-secret split) behind a single header-resolution interface. | Keeps V1 free of unbundled OAuth/deep-link/crypto packages while preserving a clean seam for **OAuth 2.1 + PKCE (`S256`) + RFC 9728/8414/8707/7591 + mTLS** in V2. |
| **`401`/`403` `WWW-Authenticate` challenge classification** | Original design collapsed auth errors into generic offline diagnostics. | Surfaces explicit auth/OAuth-unsupported diagnostics (`McpErrorKind.authRequired`) instead of misleading offline/retry behavior. |
| **`followRedirects = false`, same-origin SSE `endpoint`, and no URL `userInfo`** | Legacy SSE `endpoint` events and HTTP `3xx` redirects can point off-origin. | Prevents leaking `Authorization` or API-key headers to third-party hosts and prevents credentials from entering `mcp_servers.json`. |
| **Explicit LAN/Tailscale allowlist for `http://` + reject public `http://`** | Allows `localhost`, `127.0.0.0/8`, `::1`, RFC1918, `100.64.0.0/10` (Tailscale CGNAT), `*.local`, `*.ts.net` with caution badge. | Stops plaintext cleartext traffic over public internet hosts while supporting local/Tailscale homelabs. |
| **App-private `mcp_secrets.json` (`0600`), `android:allowBackup="false"`, and `McpSecretRedactor`** | `TaskHistoryLogger`, `PersonaMemoryService`, and `AiService` `developer.log` currently perform no secret scrubbing, and `AndroidManifest.xml` defaults `allowBackup` to on. | Stops secret values from entering device backups, logs, traces, or reflections; leaves `McpSecretStore` open for optional Keystore wrapping later. |

---

## 3. Key Codebase Constraints Surfaced During Review

1. **Fail-Open `AgentRuntimeService` Routine Confirmation Fallback:** In `lib/services/agent_runtime_service.dart` (`L146-L247`), when `!isLocalUiManual && !telegramCanHitl`, `onHumanInputRequired` is `null` while `onConfirmationRequired` returns `true` (`L246`). Passing `allowInteractiveHitl: onHumanInputRequired != null` explicitly prevents `TaskExecutor._handleAskHumanAction` (`L4888-L4900`) from auto-approving unattended MCP calls.
2. **`SkillActionTypes.normalize()` & `SkillEditorScreen` Dropdown Crash:** `lib/models/custom_skill.dart` (`L130-L141`) lowercases, converts `-` to `_`, and maps unknown hints to `'custom'`, and `lib/screens/skill_editor_screen.dart` (`L807-L812`) builds `DropdownButtonFormField` strictly from `canonicalValues`. Passthrough preservation for `mcp__*` plus dynamic dropdown population is mandatory.
3. **`AgentToolRegistry` Static vs. Multi-Instance Callers & `#37` Golden Wiring:** `supportsTool()` and `isDynamicTool()` are static while 5 callers instantiate separate registries (`TaskExecutor`, `ActionHandler`, `AiService`, `EvaluationService`, `OverlayApp`). Delegating MCP checks to `McpServerService` and passing `persona` + mock fixtures through `TaskPromptBuilder` and `EvaluationService._runLlmSingleStepCheck` unlocks `#37` Golden verification.
4. **Multi-Attachment `AgentToolResult` & `SettingsScreen` Layout Constraint:** `AgentToolResult` (`lib/models/agent_tool.dart:172`) currently holds a single `TaskAttachment? attachment`, requiring additive `List<TaskAttachment> attachments`. `test/settings_screen_test.dart` asserts no `ListView` directly inside `SettingsScreen`, requiring `McpServersScreen` as a pushed route.

---

## 4. Proposals Evaluated & Deferred / Rejected to Prevent Over-Engineering

- **Deferred OAuth 2.1 + PKCE (`S256`) + RFC 9728/8414/8707/7591 + CIMD + `mTLS` to V2:** `pubspec.yaml` lacks OAuth/deep-link/crypto packages, and headless `MacroForegroundService` cannot run browser consent flows. Staged cleanly behind `McpAuthProvider`.
- **Deferred Progressive `mcp_search_tools` Discovery to V2:** Two-hop tool search adds extra LLM turns and degrades smaller mobile/free-tier model reliability; V1 uses `AgentPersona` scoping + `mcp_prompt_tool_cap` (`20`) with compact typed signatures.
- **Rejected ~12-Layer Activation & Persistent SSE `list_changed` Subscriptions:** Wi-Fi SSID / Tailscale TUN probing is brittle on Android and idle persistent SSE streams drain battery under Doze; lazy per-run connections + 5-step fail-closed chain are simpler and reliable.
- **Rejected `elicitation/create`, `sampling`, `roots`, TOFU SHA-256 pinning, and native LLM `tools` API in V1:** Unsupported by `HumanInputType`, `pubspec.yaml` dependencies, and `TaskPromptBuilder`'s single-`"action"` contract.
