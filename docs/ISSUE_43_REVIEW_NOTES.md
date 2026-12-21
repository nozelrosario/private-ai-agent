# GitHub Issue #43 EGM Review Decisions & Architectural Notes

> **Issue:** [#43](https://github.com/nozelrosario/private-ai-agent/issues/43)  
> **Plan:** [ISSUE_43_OPENROUTER_MODELS_LOOKUP_PLAN.md](./ISSUE_43_OPENROUTER_MODELS_LOOKUP_PLAN.md)  
> **Review Protocol:** 5-Stage Elephant-Goldfish Model (`/egm-review` + `/egm-resolve`)

This note preserves the architectural decisions, codebase constraints, and rejected scope proposals from the Issue #43 brainstorm and Goldfish review.

---

## 1. OpenRouter Catalog Discovery & Endpoint Decisions

| Decision | Why It Was Chosen | What It Prevents |
|---|---|---|
| **Blank key -> `GET /models` (no `Authorization`); keyed OpenRouter -> `GET /models/user`** | OpenRouter's `/models` catalog is public, whereas `/models/user` requires Bearer auth (`401` on bad keys) and enforces account privacy/provider guardrails. | Eliminates needing a separate `GET /api/v1/key` endpoint while fixing Onboarding false-positive validation on public `/models`. |
| **Live fetch per `Fetch` tap (no 5-minute TTL cache)** | `Fetch` is strictly user-initiated, and `OnboardingScreen` + `SettingsScreen` instantiate separate `AiService` objects. | Avoids composite `(normalizedBaseUrl, keyHash)` cache-poisoning bugs and cross-isolate test leakage. |
| **4-State Pricing (`free \| paid \| dynamic \| unknown`)** | OpenRouter emits USD-per-token strings, uses `"-1"` for dynamic routers (`openrouter/auto`), and non-OpenRouter servers omit `pricing`. | Prevents `"-1"` and `null` models from matching `Free` or sorting ahead of zero-cost models, and prevents sub-cent rates from rounding to `$0.00`. |
| **Extract `ModelCatalogService` while keeping `AiService.fetchAvailableModels` delegate** | `AiService` is 1,625 lines; keeping `fetchAvailableModels` returning `Future<List<String>>` preserves external callers while screens migrate to `fetchModelCatalog`. | Isolates URL/pricing/error parsing from completion streaming and maintains clean testability via `httpClientFactory`. |

---

## 2. UI, Safety, & Token-Budget Decisions

| Decision | Why It Was Chosen | What It Prevents |
|---|---|---|
| **Filter chips limited to `Free` & `Reasoning` (drop `Tools` & `Vision`)** | `AiService` sends text-only `messages` and prompt-driven JSON (`parseAction`), not OpenAI `tools` payloads or `image_url` parts. | Prevents misleading users into expecting native image inspection or function calling, and prevents `Tools` filtering from hiding `openrouter/free`. |
| **Stateless `ModelLookupSheet` behind screen-owned `showDialog` spinner** | `HubLayout.showAdaptiveSheet` defaults `isDismissible: true` / `enableDrag: true`, and `test/navigation_back_test.dart` verifies `showDialog` + `PopScope(canPop: false)` -> `'Select a Model'` -> Back pop. | Avoids bidirectional `_apiKeyController` callbacks, keeps `compact_hub_ui.dart` untouched, and guarantees `360dp`/keyboard overflow safety + `SettingsScreen`'s `ListView`-free body invariant. |
| **Stateless reasoning-scoped `4096` floor + `'Max Output Tokens'` label rename** | Upgrading users carry `api_max_tokens = 1024`, which truncates reasoning models, whereas forcing `4096` globally causes `402` credit-reservation errors and `400` context overflows on standard models; persisting per-model flags races Settings' `_autoSave`. | Protects `openrouter/free` and reasoning models without creating persisted-state asymmetry or `_autoSave()` races, and removes label collision with `128K` context sizes. |
| **Reuse `McpServerConfig.isLanOrTailscaleHost` + `McpSecretRedactor` `extraSecrets`** | Existing codebase helpers already handle RFC1918/loopback/Tailscale CIDR checks and secret redaction. | Prevents misclassifying `Ollama Cloud` (`ollama.com`) as keyless/local, upgrades all non-LAN `http://` hosts to `https://`, keeps local Onboarding offline-tolerant, and scrubs `AiService.apiKey` across HTTP logs and exceptions. |

---

## 3. Proposals Evaluated & Rejected / Deferred

- **Rejected `GET /api/v1/key` balance checks and 5-minute TTL caching:** Redundant with `/models/user` auth and unnecessary for manual `Fetch` actions.
- **Rejected `Tools` and `Vision` filter chips:** Unsupported by `AiService`'s text-only payload schema.
- **Rejected `compute (> 64KB)` off-isolate JSON decode, `ModelCatalogErrorKind` 9-value enum, duplicate `freeFirst` sort, and unreachable custom-proxy `404` fallback:** Flagged as premature optimization or dead code during Stage 8 Zoom-Out review.
- **Rejected per-persona model overrides, fallback arrays, and `:online` suffix toggles:** Out of scope for Issue #43 global `AiService` configuration.
