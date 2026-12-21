# GitHub Issue #43 Architecture & Implementation Plan: OpenRouter Provider Preset & Metadata-Aware Model Lookup

> **GitHub Issue:** [#43](https://github.com/nozelrosario/private-ai-agent/issues/43)  
> **Review Notes:** [ISSUE_43_REVIEW_NOTES.md](./ISSUE_43_REVIEW_NOTES.md)  
> **Status:** Reviewed & Remediated via `/egm-review` (Stages 5–9 + `egm-resolve`)  
> **Author:** nozelrosario  
> **Date:** 2026-12-21  
> **Codebase Baseline:** `develop` (`7eb7fdf`)

---

## Overview

PrivateAgent routes user chat messages, agentic tasks, and background routines through a single global OpenAI-compatible provider configuration managed by [ai_service.dart](../lib/services/ai_service.dart). Although completion calls already include OpenRouter attribution headers (`HTTP-Referer`, `X-Title`), onboarding and settings lack an OpenRouter preset, and model discovery discards all `/models` metadata except raw model IDs.

This design adds an `OpenRouter` preset (`https://openrouter.ai/api/v1`, default `openrouter/free`), moves catalog discovery and pricing/capability parsing into a dedicated `ModelCatalogService`, replaces the duplicated pickers in [onboarding_screen.dart](../lib/screens/onboarding_screen.dart) and [settings_screen.dart](../lib/screens/settings_screen.dart) with one shared searchable bottom sheet, fixes URL/TLS normalization, timeout, and HTTP error surfaces, and updates reasoning-token limits and streaming diagnostics across providers.

---

## The Problem

1. **No OpenRouter Preset & Duplicated Provider Configuration:** [onboarding_screen.dart](../lib/screens/onboarding_screen.dart) and [settings_screen.dart](../lib/screens/settings_screen.dart) maintain separate preset lists (`DeepSeek`, `Groq`, `NVIDIA`, `Local Server`, `Custom`, plus `Ollama` in Onboarding vs. `Ollama Cloud` in Settings) with no `OpenRouter` preset and drifting URL/model/`Custom`-clear behaviors.
2. **Metadata-Blind & Unsearchable Model Picker:** `AiService.fetchAvailableModels` drops every `/models` field except `id`, and both screens display raw strings in unsearchable lists (`AlertDialog` in Settings, `showModalBottomSheet` in Onboarding). Users browsing large catalogs such as OpenRouter cannot search by name or ID, separate free models from paid or dynamic-pricing routers, or inspect context sizes and reasoning support.
3. **Broken Auth, Validation, & Error Surfaces on Model Discovery:**
   * `SettingsScreen._fetchModels` blocks fetching when the API key is empty, preventing unauthenticated browsing on OpenRouter or local endpoints, while `AiService.fetchAvailableModels` sends `'Authorization: Bearer '` even when the key is blank.
   * `fetchAvailableModels` fails to strip trailing `/` before appending `/models` (producing `//models`), has no HTTP timeout (locking Settings' non-dismissible spinner on stalled networks), and returns `[]` on every HTTP failure.
   * On OpenRouter, `GET /models` is public and returns `200 OK` even with an invalid API key, so `OnboardingScreen._testAndSave` falsely validates broken keys when relying on `/models`.
4. **NVIDIA-Only Reasoning Floor & Streaming Diagnostics:** `AiService._effectiveMaxTokens` raises `< 4096` to `4096` only for NVIDIA's `z-ai/glm-5.2`, leaving OpenRouter reasoning models (`openrouter/free`, DeepSeek R1, QwQ, GLM) constrained by the `1024` default. Meanwhile, Settings labels output `max_tokens` as `"Context Limit (Max Tokens)"` (colliding with model context windows), and `AiService.sendMessageStream` discards `delta['reasoning']`, breaks on `finish_reason != null` without recording its value, ignores SSE `error` frames, and throws a hardcoded `"try another NVIDIA model"` message.
5. **Save Races, Retry Waste, Isolate Drift, & Unredacted Keys:** Tapping multi-field presets in Settings triggers overlapping `_autoSave` writes across text listeners; `AiService.sendTaskMessage` retries all non-200 HTTP failures (including deterministic `400`–`404` client/credit errors) up to 4 times (5 total attempts); [overlay_main.dart](../lib/overlay_main.dart) (`OverlayApp`, running in a separate Flutter isolate) never reloads `AiService` preferences via `prefs.reload()`; and `AiService` omits `apiKey` scrubbing when invoking [McpSecretRedactor](../lib/services/mcp_auth_provider.dart) or logging errors.

---

## Goals

* **OpenRouter Preset & Shared Host Rules:** Add an `OpenRouter` preset (`https://openrouter.ai/api/v1`, default `openrouter/free`) across Onboarding and Settings while keeping single global `AiService` scope and existing form layouts intact.
* **Shared Searchable Lookup Bottom Sheet:** Replace duplicated model pickers in Onboarding and Settings with a stateless bottom sheet (`ModelLookupSheet`) offering search (`name` and `id`), `Free` and `Reasoning` filter chips, sorting (`Lowest Price`, `Largest Context`, `A–Z`), and 2-line rows (`FREE` or `$in / $out per 1M`, context size, `Reasoning` badge) that hide unavailable metadata on minimal providers.
* **Accurate Catalog Discovery & Key Validation:** Extract `ModelCatalogService` with base-URL normalization, non-LAN TLS enforcement, 15-second HTTP timeout, omitted `Authorization` on blank keys, OpenRouter `GET /models` (blank key) vs. `GET /models/user` (keyed), 4-state pricing parsing (`free`, `paid`, `dynamic`, `unknown`), redacted HTTP error messages, and Onboarding `fetchModelCatalog` validation (while keeping `AiService.fetchAvailableModels` backwards-compatible for `List<String>` callers).
* **Reasoning Budgets, Streaming, & Runtime Fixes:** Rename Settings' token input to `'Max Output Tokens'`, generalize the `4096` reasoning floor statelessly beyond NVIDIA, update `sendMessageStream` (`finish_reason` tracking, `delta['reasoning']` telemetry, buffered `<think>` filtering, SSE `error` surfacing, provider-agnostic error text), skip retries on non-transient `4xx` responses, scrub `AiService.apiKey` on HTTP logs/errors, batch Settings preset writes, and reload `AiService` in `OverlayApp`.

---

## Non-Goals

* **No `Tools` or `Vision` Catalog Filters:** `AiService` sends text-only `messages` and prompt-driven JSON (`parseAction`), not OpenAI native `tools` schemas or multimodal `image_url` payloads; advertising `Tools`/`Vision` filters is excluded until native payload support exists.
* **No `GET /api/v1/key` Endpoint or 5-Minute TTL Cache:** `GET /models/user` already validates OpenRouter keys (`401`) and enforces account guardrails, and `Fetch` executes live per tap without an in-memory TTL cache or separate key-balance endpoint.
* **No Per-Persona or Fallback Model Routing:** `AgentPersona`, `AutonomousRoutine`, and `TransferBundle` schemas remain unchanged; only global `AiService` configuration is modified.
* **No `:online` Suffix Toggle:** OpenRouter web-search modifiers (`:online`) remain out of scope (external live lookups use Issue #38 MCP tools documented in [ISSUE_38_MCP_CLIENT_PLAN.md](./ISSUE_38_MCP_CLIENT_PLAN.md)).

---

## Critical User Journeys (CUJs)

### CUJ 1: First-Time Onboarding on OpenRouter
* **Given:** A user on Step 3 of Onboarding with empty `API Key`, `Base URL`, and `Model` fields.
* **When:** The user taps the `OpenRouter` provider card, taps browse models before entering a key, filters by `Free` or searches by name, selects a model (or keeps `openrouter/free`), pastes an API key, and taps `Finish Setup`.
* **Then:** Choosing `OpenRouter` populates `https://openrouter.ai/api/v1` and `openrouter/free` with a brief notice that completions require an API key and `openrouter/free` routes requests to third-party free providers. Browsing without a key queries `GET /models` with no `Authorization` header and opens the searchable bottom sheet. `Finish Setup` validates the entered key via `GET /models/user` (accepting `200 OK` with a notice if account guardrails return an empty catalog, and blocking with a `401` message if invalid) before saving settings and opening the home screen.

### CUJ 2: Filtering, Sorting, & Switching Models in Settings
* **Given:** A user on Settings (with an existing provider key and model) on a `360dp` phone screen.
* **When:** The user taps the `OpenRouter` preset chip, taps `Fetch` (either with the retained key, after clearing the key, or after updating it), searches with the on-screen keyboard open, toggles `Free` or `Reasoning`, switches sort order, and selects a model row.
* **Then:** The preset updates URL and default model in one atomic save. If a previous provider's key fails with `401` on OpenRouter, Settings displays an actionable error noting that clearing the key allows public catalog browsing. On success, the bottom sheet renders within `360dp` width above the keyboard, keeps dynamic `"-1"` routers (`openrouter/auto`) out of `Free`, formats per-1M pricing and context size without clipping, and preserves Settings' single-column scroll layout.

### CUJ 3: Minimal OpenAI-Compatible & Local/LAN Providers
* **Given:** A user configured for `DeepSeek`, `Groq`, `NVIDIA`, `Ollama`, `Ollama Cloud`, or a local/LAN server (which return `{id}` records without pricing, context, or `supported_parameters` metadata).
* **When:** The user taps `Fetch` or completes Onboarding (including when a local/LAN server is offline).
* **Then:** `NVIDIA` continues filtering to verified free NIM chat models; local/LAN servers omit `Authorization` when unkeyed and are permitted to complete Onboarding when offline; remote endpoints (including `Ollama Cloud` at `https://ollama.com/v1`) require an API key on Onboarding and surface redacted HTTP status messages on `401`/`403`; and the lookup bottom sheet hides unavailable `Free`/`Reasoning` chips and `Price`/`Context` sorts while keeping search, `A–Z`, and Android Back dismissal intact.

### CUJ 4: Reasoning Execution & Failure Diagnostics
* **Given:** A user runs streaming chat or a multi-step task on `openrouter/free` or a reasoning model while `Max Output Tokens` in Settings is `1024`.
* **When:** The model emits chain-of-thought tokens (`<think>` or `delta['reasoning']`), stops with `finish_reason == 'length'`, or returns an HTTP `400`–`499` error (`402` credits vs. `429` rate limit).
* **Then:** `AiService` applies the `4096` token floor statelessly for `nvidiaDefaultModel`, `openrouter/free`, and known reasoning IDs, parses cross-chunk `<think>` blocks and SSE `error` frames, reports provider-agnostic truncation diagnostics referencing `Max Output Tokens`, aborts immediately without retries on non-transient `4xx` responses (such as `400`–`404`, including `402` credit exhaustion) while retrying transient `408`/`429`/`5xx` responses with bounded backoff, and reloads settings inside the overlay isolate before task runs.

---

## Technical Plan (Architecture)

```text
  OnboardingScreen ──┐
                     ├──► AiService.fetchModelCatalog ──► ModelCatalogService
  SettingsScreen ────┘                                     ├─ normalizeBaseUrl() + non-LAN TLS
         │                                                 ├─ GET /models (blank) or /models/user (OpenRouter keyed)
         ├──► ModelLookupSheet (stateless)                 ├─ 15s HTTP timeout, 4-state pricing & metadata flags
         │                                                 └─ shared error parser + McpSecretRedactor
         ▼
  AiService (lib/services/)
   ├─ fetchAvailableModels()  [List<String> delegate -> fetchModelCatalog]
   ├─ init(forceReload)       [synced in OverlayApp._sendTask]
   ├─ _effectiveMaxTokens     [stateless reasoning 4096 floor]
   ├─ sendMessageStream()     [buffered <think>, finish_reason, delta.reasoning, SSE error]
   └─ sendTaskMessage()       [non-retryable 4xx cutoff except 408/429]
```

### 1. Shared Host Rules, Provider Presets, & URL Normalization
* **Hosted Constants & Shared LAN Helper:** Co-locate hosted provider defaults (`OpenRouter`, `DeepSeek`, `Groq`, `NVIDIA`) in `AiService` / `ModelCatalogService` while keeping Onboarding's local `Ollama` (`http://10.0.2.2:11434/v1`) and Settings' `Ollama Cloud` (`https://ollama.com/v1`) distinct. Reuse [McpServerConfig.isLanOrTailscaleHost](../lib/models/mcp_server.dart) (via a shared `ModelCatalogService.isLocalOrLanBaseUrl` helper) to distinguish local/LAN endpoints from remote cloud hosts—replacing brittle port-only heuristics so `Ollama Cloud` requires an API key while LAN servers on arbitrary ports remain keyless and offline-tolerant in Onboarding.
* **Single URL & TLS Normalizer:** Normalize base URLs uniformly before saving or calling endpoints: trim whitespace, strip trailing slashes and endpoint suffixes (`/chat/completions`, `/models/user`, `/models`), and upgrade cleartext `http://` to `https://` for all non-LAN/non-loopback hosts. Guard placeholder hosts containing `.X` (such as Settings' default `Local Server` template) before issuing network requests.
* **Preset Atomicity, `Custom` Semantics, & Privacy Notice:** Batch multi-field preset chip updates in `SettingsScreen` so base URL and default model persist together in one save instead of firing overlapping listener writes. Clarify `Custom` semantics (`SettingsScreen` clears all three fields and updates stored values consistently; `OnboardingScreen` clears URL and model while retaining typed keys). Display an inline OpenRouter note (via reactive `ListenableBuilder` around URL and key inputs) reminding users that completions require an API key and `openrouter/free` routes prompts across third-party free providers.

### 2. Extracted `ModelCatalogService` & Compatibility Seam
* **Service Extraction:** Extract model discovery, HTTP error parsing, metadata projection, and filtering/sorting into `ModelCatalogService`, leaving `AiService` (`lib/services/ai_service.dart`) focused on completions, prompts, and JSON repair. Wire an optional `http.Client Function()` constructor seam on `AiService` and `ModelCatalogService` so both catalog and completion tests can inject mock HTTP clients.
* **Endpoint Routing & Key Validation:**
  * Strip optional leading `Bearer ` from transient `apiKey` inputs and omit the `Authorization` header when empty.
  * When `isOpenRouterBaseUrl(normalizedBaseUrl)` (`host == 'openrouter.ai'`) and `cleanKey` is non-empty, request `GET $normalizedBaseUrl/models/user`; in all other cases (blank key, custom proxies, or non-OpenRouter hosts), request `GET $normalizedBaseUrl/models`. Keep `AiService.filterNvidiaFreeModels()` active when `isNvidiaBaseUrl(normalizedBaseUrl)`.
  * Enforce a 15-second HTTP timeout, send OpenRouter attribution headers (`HTTP-Referer`, `X-Title`), decode responses with UTF-8 fallback, share one OpenAI JSON error extractor across `ModelCatalogService` and `AiService`, scrub `apiKey` via `McpSecretRedactor.scrubText(..., extraSecrets: ...)`, emit structured `developer.log` telemetry, and throw `ModelCatalogException` on HTTP/network failure.
* **Backwards Compatibility & Onboarding Verification:** Keep `AiService.fetchAvailableModels(baseUrl, apiKey)` returning `Future<List<String>>` (`[]` on error) by delegating to `fetchModelCatalog`, while updating screens and `_StubFetchAiService` in [navigation_back_test.dart](../test/navigation_back_test.dart) to use `fetchModelCatalog`. Update `OnboardingScreen._testAndSave` to treat HTTP `200` on OpenRouter `/models/user` as valid even when account guardrails return `0` models (displaying a non-blocking notice) while preserving offline `network`/`timeout` tolerance for local/LAN hosts and omitting any hidden API key on local saves.

### 3. Metadata Projection & Stateless Lookup Bottom Sheet (`ModelLookupSheet`)
* **Compact `AiModelInfo` Projection & 4-State Pricing:** Project `/models` entries directly to immutable `AiModelInfo` models (discarding `description` and `per_request_limits`):
  * **4-State Pricing (`ModelPricingTier`):** Classify `free` (zero token/request/image fees, or `:free` / `openrouter/free` / verified NVIDIA free), `dynamic` (negative sentinel prices such as `"-1"` on `openrouter/auto`), `paid` (positive per-token price scaled per 1M tokens with adaptive precision down to `<$0.0001`), and `unknown` (missing pricing on non-OpenRouter hosts).
  * **Payload-Driven Capability Flags:** Track `hasPricingMetadata` strictly from raw `pricing` map presence, `hasContextMetadata` from positive `context_length` / `context_window` presence, and `hasReasoningMetadata` strictly from payload `supported_parameters` presence—evaluating reasoning ID heuristics only when `supported_parameters` is absent (plus `openrouter/free` and `nvidiaDefaultModel`) so minimal providers never expose empty `Free`/`Reasoning` filter chips.
* **Stateless `ModelLookupSheet` (`lib/widgets/model_lookup_sheet.dart`):**
  * Caller screens (`SettingsScreen`, `OnboardingScreen`) execute `fetchModelCatalog`, manage the existing non-dismissible `showDialog` loading indicator (preserving Android Back behavior in [navigation_back_test.dart](../test/navigation_back_test.dart)) and initial HTTP error SnackBars/banners (suggesting clearing the key on `401`), and pass the fetched `ModelCatalogResult` into `ModelLookupSheet.show(...)`.
  * Render `ModelLookupSheet` via [HubLayout.showAdaptiveSheet](../lib/widgets/compact_hub_ui.dart) with `viewInsets` padding inside the sheet builder, preserving `SettingsScreen`'s `SingleChildScrollView` + `Column` body (`test/settings_screen_test.dart` asserts `find.byType(ListView), findsNothing` on `SettingsScreen` itself to prevent nested-scroll stickiness).
  * Support search (`name` and `id`), metadata-gated `Free` and `Reasoning` filter chips (combined with `AND`), sort selector (`Lowest Price` gated on `hasPricingMetadata`, `Largest Context` gated on `hasContextMetadata`, `A–Z` always available), an optional in-sheet `Refresh` button that keeps prior rows visible behind an inline retry banner on failure, distinct empty-server vs. empty-filter (`Clear filters`) views, and `360dp`-safe 2-line rows using `MicroMetaPill`, `Wrap`, and `TextOverflow.ellipsis`.

### 4. Stateless Reasoning Token Budget, Streaming Diagnostics, & Isolate Sync
* **Label Rename & Stateless `4096` Floor:** Rename Settings' `'Context Limit (Max Tokens)'` field to `'Max Output Tokens'`. Keep `AiService._effectiveMaxTokens` stateless (no extra `SharedPreferences` keys): raise `< 4096` to `4096` for `nvidiaDefaultModel`, `openrouter/free`, and known reasoning ID tokens (complementing `_resolveMaxTokens`, which applies per-call `minMaxTokens` ceilings such as `sendStructuredJsonRequest`'s `4096 -> 8192` escalation). `AiService.isConfigured` continues checking whether `apiKey` is non-empty.
* **Streaming, Non-Retry `4xx`, Secret Scrubbing, & Isolate Reload:**
  * Update `AiService.sendMessageStream` to track `finish_reason`, inspect `delta['reasoning']` / `delta['reasoning_content']` counters for telemetry, parse `<think>` / `</think>` safely across chunk boundaries, isolate `FormatException` during SSE JSON decoding so SSE `"error"` payloads propagate, close `http.Client` in `try/finally`, roll back the trailing user turn in `activeHistory` on failure (trimming `> 20` entries only after success), and emit provider-agnostic diagnostics referencing `Max Output Tokens` when `finish_reason == 'length'`.
  * Abort `sendTaskMessage` immediately without retries on non-transient `4xx` HTTP statuses (`400 <= statusCode < 500` excluding `408` and `429`), scrub `apiKey` across `sendMessage`, `sendMessageStream`, and `sendTaskMessage` logs and exceptions, and reload `AiService` inside `OverlayApp._sendTask()` (`lib/overlay_main.dart`) via `AiService.init(forceReload: true)`.

---

## Alternatives Considered

### Alternative A: Expose `Tools` and `Vision` Capability Filter Chips
* **Pros:** Surfaces OpenRouter's `supported_parameters` (`tools`) and `architecture.input_modalities` (`image`) metadata directly in the lookup modal.
* **Cons:** `AiService` sends text-only `messages` and prompt-based JSON actions (`parseAction`), never OpenAI native `tools` schemas or multimodal `image_url` payloads. Showing `Tools`/`Vision` chips implies native image inspection or function-calling support that does not exist, hides `openrouter/free` when router metadata omits `tools`, and crowds `360dp` rows.
* **Reason for Rejection:** Scope and accuracy trade-off: keep filter chips aligned with runtime capabilities (`Free` and `Reasoning` only) until `AiService` implements native `tools` or image payload blocks.

### Alternative B: Add `GET /api/v1/key` Verification and a 5-Minute In-Memory TTL Cache
* **Pros:** Inspects OpenRouter key spend limits (`limit_remaining`) during Onboarding and caches the `/models` payload across repeated popup opens.
* **Cons:** `GET /models/user` already authenticates keys (`401`) and enforces OpenRouter guardrails, whereas checking `limit_remaining` risks false failures on `$0`-capped free-only keys. Meanwhile, `OnboardingScreen` and `SettingsScreen` instantiate separate `AiService` objects, so TTL caching adds cross-instance and key-change invalidation complexity for a user-triggered button.
* **Reason for Rejection:** Complexity trade-off: use live `GET /models` (blank) and `GET /models/user` (keyed) per `Fetch` tap inside `ModelCatalogService` with zero `/key` endpoint and zero TTL caching.

### Alternative C: Enforce an Unconditional `4096` `max_tokens` Floor Globally (or Persist Per-Model Caps)
* **Pros:** Applies `4096` headroom uniformly across all models or remembers catalog metadata (`api_model_supports_reasoning`, `api_model_context_length`) across restarts.
* **Cons:** Applying `4096` globally overrides explicit user `Max Output Tokens` budgets `< 4096` on standard non-reasoning models, causing unnecessary `HTTP 402` credit-reservation errors on low-balance paid keys and `HTTP 400` context overflows on small `4K`/`8K` models. Persisting per-model flags creates behavioral asymmetry between picked vs. manually typed models and races Settings' `_autoSave` listeners.
* **Reason for Rejection:** Scope and state-consistency trade-off: keep the `4096` floor stateless and limited to `nvidiaDefaultModel`, `openrouter/free`, and reasoning ID patterns while renaming Settings' label to `'Max Output Tokens'`.

### Alternative D: Build an OpenRouter-Only Model Picker
* **Pros:** Leaves `SettingsScreen` and `OnboardingScreen` pickers for DeepSeek, Groq, NVIDIA, Ollama, and Local Server untouched.
* **Cons:** Retains duplicated `AlertDialog` and `showModalBottomSheet` picker code across two screens, keeps trailing-slash and missing-timeout bugs on other providers, and leaves non-OpenRouter users without search or HTTP error reporting.
* **Reason for Rejection:** Maintainability trade-off: share one stateless data-driven `ModelLookupSheet` across both screens and all providers, hiding unavailable metadata controls.

### Alternative E: Default the OpenRouter Preset to `openrouter/auto` or a Specific `:free` Slug
* **Pros:** `openrouter/auto` optimizes across paid models; a fixed `:free` model avoids per-request routing variance.
* **Cons:** `openrouter/auto` routes to paid models (spending credits, reporting `"-1"` dynamic pricing, and failing with `402` on free accounts), while individual `:free` slugs break whenever OpenRouter deprecates upstream endpoints.
* **Reason for Rejection:** Reliability and zero-cost default trade-off: default `OpenRouter` to `openrouter/free` while letting users pick any concrete model via `Fetch`.

### Alternative F: Add Per-Persona Model Overrides and Fallback Model Arrays
* **Pros:** Lets specialized personas choose separate OpenRouter models or fail over automatically on `429` limits.
* **Cons:** Requires schema changes across `AgentPersona`, `PersonaEditorScreen`, `TransferBundle`, and `EvaluationService` outside preset and catalog lookup scope.
* **Reason for Rejection:** Scope boundary: keep Issue [#43](https://github.com/nozelrosario/private-ai-agent/issues/43) restricted to the global `AiService` configuration.

---

## Non-Functional Requirements

* **Security & Privacy:** Never write plaintext `AiService.apiKey` values into `developer.log`, SnackBars, or validation messages; scrub all HTTP error details via `McpSecretRedactor.scrubText(..., extraSecrets: ...)`. Upgrade all non-LAN/non-loopback `http://` base URLs to `https://`, and omit hidden API keys when saving local/LAN Onboarding configurations.
* **Performance & Mobile Ergonomics:** Project `/models` JSON immediately into compact `AiModelInfo` objects (discarding `description` and `per_request_limits`) and render rows lazily with `ListView.builder` inside `HubLayout.showAdaptiveSheet` (`maxWidth: 540`) without `RenderFlex` overflow on `360dp` viewports or open soft keyboards.
* **Backward Compatibility:** Existing `SharedPreferences` keys (`api_key`, `api_base_url`, `api_model`, `api_max_tokens`) and `AiService.fetchAvailableModels(baseUrl, apiKey)` remain backwards-compatible for existing callers and upgrades.

---

## Risks & Mitigations

* **Third-Party Prompt Routing & Privacy on `openrouter/free`:** `openrouter/free` dynamically routes each request across active third-party free providers, exposing phone screen/notification context unless restricted by account data policies, and free endpoints enforce strict rate/daily caps with variable JSON adherence. *Mitigation:* Show an inline OpenRouter helper note advising users of third-party free routing and API key requirements, allow one-tap pinning of concrete models via `Fetch`, and stop retrying deterministic `4xx` responses so quota is not wasted.
* **Reasoning `4096` Floor vs. Low-Credit `HTTP 402` & Small Context Windows:** Reasoning models (`openrouter/free`, `z-ai/glm-5.2`, DeepSeek R1/QwQ) still request at least `4096` output tokens when `_maxTokens < 4096`, which can trigger OpenRouter `HTTP 402` upfront credit checks on low-balance accounts or `HTTP 400` context overflows on small `4K`/`8K` models when combined with large system/accessibility prompts. *Mitigation:* Scope the floor strictly to reasoning targets so standard models obey explicit `< 4096` limits, rename the setting to `'Max Output Tokens'`, and surface clear error messages guiding low-credit users to `:free` models or higher-context endpoints.
* **Upstream Schema Drift & Unauthenticated Rate Limits:** OpenRouter can change `pricing` formats (such as `"-1"` dynamic sentinels or scientific notation) or rate-limit unauthenticated `/models` calls (`429`), and `/models/user` can return `0` models under strict account privacy rules. *Mitigation:* Parse pricing defensively with 4-state classification (sorting `dynamic` and `unknown` after `paid`), surface `429` `Retry-After` guidance when present, treat `200 OK` with `0` models on keyed `/models/user` as valid credentials with an explicit notice, and enforce 15s HTTP timeouts with `try/finally` socket cleanup.
* **Cross-Isolate State Drift (`OverlayApp`):** Updating provider/model/token settings in the main UI isolate does not update the background overlay isolate (`lib/overlay_main.dart`). *Mitigation:* Call `await _aiService.init(forceReload: true)` (`prefs.reload()`) in `OverlayApp._sendTask()` before task execution.

---

## Detailed Implementation Plan

### Target Scope & File Boundary

* **Create:**
  * `lib/models/ai_model_info.dart`: `AiProviderPreset` (hosted defaults + screen preset lists), `ModelPricingTier` (`free`, `paid`, `dynamic`, `unknown`), `AiModelInfo` (`id`, `name`, `pricingTier`, `promptPricePerMillion`, `completionPricePerMillion`, `contextLength`, `supportsReasoning`, `isNvidiaVerifiedFree`), `ModelCatalogResult` (`models`, `hasPricingMetadata`, `hasContextMetadata`, `hasReasoningMetadata`, `sourceEndpoint`), `ModelLookupSort` (`priceAsc`, `largestContext`, `alphabetical`), and `ModelCatalogException` (`message`, `statusCode`, `details`).
  * `lib/services/model_catalog_service.dart`: URL normalization, `isLocalOrLanBaseUrl` (delegating to `McpServerConfig.isLanOrTailscaleHost`), `isOpenRouterBaseUrl`, OpenRouter/generic `/models` & `/models/user` fetching, 15s timeout, synchronous JSON decode + UTF-8 fallback, 4-state pricing & reasoning projection, `McpSecretRedactor` scrubbing, shared OpenAI HTTP error parser, `developer.log` telemetry, and injectable `http.Client Function()` seam.
  * `lib/widgets/model_lookup_sheet.dart`: Stateless, `360dp`- and IME-safe adaptive bottom sheet (`ModelLookupSheet.show(...)`) shared by `SettingsScreen` and `OnboardingScreen`.
  * `test/model_catalog_service_test.dart`: Unit tests for URL/TLS normalization, blank-key `Authorization` omission, `/models` vs `/models/user` routing, 4-state pricing (`"-1"`, scientific notation, sub-cent, `<$0.0001`, `null`), payload-only metadata flags, reasoning ID heuristics, HTTP error classification, and key scrubbing.
* **Modify:**
  * [lib/services/ai_service.dart](../lib/services/ai_service.dart): OpenRouter constants (`openRouterBaseUrl`, `openRouterDefaultModel`, `isOpenRouterBaseUrl`), optional `AiService({http.Client Function()? httpClientFactory, ModelCatalogService? catalogService})` constructor used by all HTTP methods (`sendMessage`, `sendMessageStream`, `sendTaskMessage`, `fetchModelCatalog`), shared URL normalization (`_resolveCompletionsUrl`, `isNvidiaBaseUrl`, `saveSettings`, `init`), `init({bool forceReload = false})`, backwards-compatible `fetchAvailableModels` delegate, stateless reasoning-scoped `4096` `_effectiveMaxTokens` + `@visibleForTesting effectiveMaxTokensForTest`, `sendMessageStream` (`finish_reason`, `delta['reasoning']`, buffered `<think>`, `on FormatException` SSE decode, `try/finally` close, provider-agnostic error text, `activeHistory` rollback & post-turn trim), `sendTaskMessage` non-retry `4xx` cutoff (excluding `408`/`429`) + `'Max Output Tokens'` message, and `McpSecretRedactor` key scrubbing across completion paths.
  * [lib/overlay_main.dart](../lib/overlay_main.dart): Call `await _aiService.init(forceReload: true)` in `OverlayApp._sendTask()`.
  * [lib/screens/settings_screen.dart](../lib/screens/settings_screen.dart): Add `OpenRouter` preset chip, set default models on `DeepSeek`/`Groq` chips, batch preset updates atomically, clear fields consistently on `Custom`, rename `'Context Limit (Max Tokens)'` to `'Max Output Tokens'`, wrap OpenRouter helper/empty-key notice in `ListenableBuilder`, remove `apiKey.isEmpty` gate in `_fetchModels`, keep `showDialog` non-dismissible spinner + error SnackBar (`401` key-clear hint) in `_fetchModels`, and present `ModelLookupSheet.show(...)` while keeping `SettingsScreen`'s scroll body free of `ListView`.
  * [lib/screens/onboarding_screen.dart](../lib/screens/onboarding_screen.dart): Add `OpenRouter` provider card (`Icons.alt_route_rounded`) and `'openrouter'` branch in `_selectProvider`, distinguish remote `'ollama_cloud'` (`ollama.com`) from local/LAN hosts via `ModelCatalogService.isLocalOrLanBaseUrl`, hydrate `_loadAiDefaults()` whenever stored `baseUrl`/`model` exist, sync `_selectedProvider` on `_baseUrlController` edits, omit hidden `_apiKeyController` on local saves, update Step 3 browse icon (`Icons.manage_search_rounded`, `'Browse & search models'`) + `_fetchModels` to `ModelLookupSheet.show(...)`, and verify keys in `_testAndSave` via `fetchModelCatalog` (allowing offline `network`/`timeout` tolerance for local/LAN hosts and accepting `200 OK` empty-guardrail `/models/user` responses with notice).
  * [test/ai_service_test.dart](../test/ai_service_test.dart): Unit tests for `isOpenRouterBaseUrl`, URL normalization, stateless reasoning `_effectiveMaxTokens` (`effectiveMaxTokensForTest`), `sendMessageStream` (`delta['reasoning']`, buffered `<think>`, `finish_reason == 'length'`, SSE `error`, `activeHistory` rollback, provider-agnostic error), non-retry `4xx` in `sendTaskMessage`, `McpSecretRedactor` scrubbing, and `init(forceReload: true)`.
  * [test/navigation_back_test.dart](../test/navigation_back_test.dart): Update `_StubFetchAiService` to override `fetchModelCatalog` (keeping `fetchAvailableModels` stubbed too) and verify `Fetch` spinner + `'Select a Model'` Android back dismissal.
  * [test/settings_screen_test.dart](../test/settings_screen_test.dart): Accept optional `AiService? aiService` in `buildTestSettingsScreen`, add widget tests for `OpenRouter` chip, `'Max Output Tokens'` label, blank-key `Fetch`, `360x640` lookup overflow safety, and `ListView`-free `SettingsScreen` body.
  * [README.md](../README.md), [KNOWLEDGE_BASE.md](../KNOWLEDGE_BASE.md), [docs/KNOWLEDGE_BASE.md](./KNOWLEDGE_BASE.md): Update `README.md` (provider quick-select presets & OpenRouter setup), `KNOWLEDGE_BASE.md` (file tree & Issue #43 plan links), and `docs/KNOWLEDGE_BASE.md` (detailed subsystem inventory, presets, `ModelCatalogService`, `ModelLookupSheet`, and reasoning token handling).
* **Explicit Exclusions (Not Modified):**
  * [pubspec.yaml](../pubspec.yaml) (no new dependencies), [lib/widgets/compact_hub_ui.dart](../lib/widgets/compact_hub_ui.dart), [lib/services/mcp_auth_provider.dart](../lib/services/mcp_auth_provider.dart), `lib/models/agent_persona.dart`, `lib/models/autonomous_routine.dart`, `lib/models/transfer_bundle.dart`, `lib/services/persona_router_service.dart`, `lib/services/evaluation_service.dart`, and all `android/` Kotlin files.

### Phased Execution & Implementation Specifications

#### Phase 1: Models, Presets, & `ModelCatalogService` (`lib/models/ai_model_info.dart`, `lib/services/model_catalog_service.dart`)
1. **DTOs & Provider Presets (`lib/models/ai_model_info.dart`):**
   * `enum ModelPricingTier { free, paid, dynamic, unknown }`
   * `enum ModelLookupSort { priceAsc, largestContext, alphabetical }`
   * `class AiModelInfo`: `final String id; final String name; final ModelPricingTier pricingTier; final double? promptPricePerMillion; final double? completionPricePerMillion; final int? contextLength; final bool supportsReasoning; final bool isNvidiaVerifiedFree;`
   * `class ModelCatalogResult`: `final List<AiModelInfo> models; final bool hasPricingMetadata; final bool hasContextMetadata; final bool hasReasoningMetadata; final String sourceEndpoint;` (`'/models'` | `'/models/user'` | `'stub'`)
   * `class ModelCatalogException implements Exception`: `final String message; final int? statusCode; final String? details;` (appends truncated `details` when status is unmapped/`400`/`5xx`).
   * `class AiProviderPreset`: `id`, `label`, `baseUrl`, `defaultModel`, `requiresApiKey`, plus `static String detectIdFromBaseUrl(String baseUrl)`:
     * `openrouter.ai` -> `'openrouter'`, `integrate.api.nvidia.com` -> `'nvidia'`, `api.deepseek.com` -> `'deepseek'`, `api.groq.com` -> `'groq'`, `ollama.com` -> `'ollama_cloud'`, `isLocalOrLanBaseUrl(baseUrl)` with `:11434` -> `'ollama'`, `isLocalOrLanBaseUrl(baseUrl)` -> `'local'`, else `'custom'`.
     * Screen presets preserve existing local/cloud Ollama defaults (`Onboarding`: `DeepSeek`, `Groq`, `OpenRouter`, `NVIDIA`, `Ollama` `http://10.0.2.2:11434/v1` / `gemma2`, `Local Server` `http://10.0.2.2:1234/v1` / `qwen2.5-7b-instruct`, `Custom`; `Settings`: `Local Server` `http://192.168.1.X:8080/v1`, `Ollama Cloud` `https://ollama.com/v1` / `gemma3:4b`, `DeepSeek` `https://api.deepseek.com` / `deepseek-chat`, `Groq` `https://api.groq.com/openai/v1` / `llama-3.3-70b-versatile`, `NVIDIA`, `OpenRouter`, `Custom`).
2. **URL Normalization, Local/LAN Detection, & Key Sanitization (`ModelCatalogService`):**
   * `normalizeBaseUrl(String raw)`: trim whitespace, strip trailing `/`, strip trailing `/chat/completions`, `/models/user`, or `/models` (case-insensitive, stripping `/models/user` before `/models`), strip trailing `/`. If `uri.scheme == 'http'` and `!isLocalOrLanBaseUrl(normalized)`, rewrite scheme to `'https'`.
   * `isLocalOrLanBaseUrl(String baseUrl)`: inspect `Uri.tryParse(raw)?.host` via `McpServerConfig.isLanOrTailscaleHost` (supporting `localhost`, `127.x`, `10.x` including `10.0.2.2`, `172.16–31.x`, `192.168.x`, `.local`, `.ts.net`). Reject placeholder `.X` hosts (e.g., `192.168.1.X`) in `fetchCatalog` with a prompt to replace `.X` with the LAN IP.
   * `normalizeApiKey(String raw)`: trim and strip case-insensitive leading `Bearer `.
   * `isOpenRouterBaseUrl(String baseUrl)`: `Uri.tryParse(normalizeBaseUrl(baseUrl))?.host.toLowerCase() == 'openrouter.ai'`.
3. **Live Catalog Fetch & Error Parsing (`ModelCatalogService.fetchCatalog`):**
   * Reject empty `normalizedBaseUrl` or `.X` placeholder URLs immediately with `ModelCatalogException`.
   * Endpoint selection: if `isOpenRouterBaseUrl(normalizedBaseUrl)` and `cleanKey.isNotEmpty`, request `GET $normalizedBaseUrl/models/user`; otherwise request `GET $normalizedBaseUrl/models`.
   * Headers: `'Accept': 'application/json'`, `'HTTP-Referer': 'https://github.com/nozelrosario/private-ai-agent'`, `'X-Title': 'PrivateAgent'`; include `'Authorization': 'Bearer $cleanKey'` only when `cleanKey.isNotEmpty`.
   * Execute `GET` with 15s `.timeout(...)` and `try/finally { client.close(); }`.
   * Decode body with `utf8.decode(response.bodyBytes, allowMalformed: true)`. On non-200 or network/timeout exceptions, extract nested error text (`error.message`, `error.metadata.raw`, string `error`) via a shared `extractApiErrorMessage` helper, scrub with `McpSecretRedactor.scrubText(..., extraSecrets: [cleanKey])`, truncate details to 220 chars, map `401`/`402`/`403`/`404`/`429` (`Retry-After` if present)/`5xx`/`TimeoutException` into `ModelCatalogException`, and log structured telemetry via `developer.log(..., name: 'ModelCatalogService')`.
4. **4-State Pricing, Metadata Flags, Filtering & Sorting:**
   * Filter `data` `List` (or top-level `List`) to `Map` entries with non-empty `id`.
   * If `AiService.isNvidiaBaseUrl(normalizedBaseUrl)`, intersect IDs against `AiService.nvidiaFreeChatModels` first (marking `isNvidiaVerifiedFree = true`).
   * Parse `contextLength` via `JsonHelpers.asInt(m['context_length'] ?? m['context_window'], fallback: 0)` (`> 0 ? val : null`).
   * Check raw payload flags before fallback heuristics: `hasRawPricing = m['pricing'] is Map`, `hasRawSupportedParams = m['supported_parameters'] is List`.
   * `supportsReasoning`: if `hasRawSupportedParams`, check whether `JsonHelpers.asStringList(m['supported_parameters'])` contains `'reasoning'` or `'include_reasoning'` (plus `id == 'openrouter/free' || id == AiService.nvidiaDefaultModel`); if `supported_parameters` is absent, fall back to `ModelCatalogService.inferReasoningFromId(id)`.
   * `pricingTier`: inspect `m['pricing']` (`prompt`, `completion`, `request`, `image` via `double.tryParse`): negative fee (`< 0`, such as `"-1"`) -> `dynamic`; missing `pricing` or null `prompt`/`completion` -> `free` if `isNvidiaVerifiedFree || id == 'openrouter/free' || id.toLowerCase().endsWith(':free')`, else `unknown`; non-negative all-zero fees -> `free`; positive -> `paid` (`* 1_000_000` per 1M tokens). Format paid prices `< $0.0001` as `<$0.0001`, `< $0.01` up to 4 decimals, `< $1.0` up to 3 decimals trimmed, `>= $1.0` 2 decimals. Format `contextLength` pills as `>= 1_000_000` -> `M ctx` and `>= 1000` -> `K ctx` (rounded integer).
   * Aggregate catalog flags: `hasPricingMetadata` (any model had raw `pricing` map), `hasContextMetadata` (any model has non-null `contextLength`), `hasReasoningMetadata` (any model had `supported_parameters` list).
   * `filterAndSort`: case-insensitive `name`/`id` search, `AND` across active `Free` and `Reasoning` filters, `priceAsc` (`free` < `paid` ascending < `dynamic` < `unknown`, tie-breaking by `id`), `largestContext` (`contextLength` desc, `null` last, tie-breaking by `id`), `alphabetical` (case-insensitive `id`).

#### Phase 2: `AiService` & `OverlayApp` Runtime Hardening (`lib/services/ai_service.dart`, `lib/overlay_main.dart`)
1. **Constructor Injection, Presets, & Isolate Reload:**
   * Add `openRouterBaseUrl`, `openRouterDefaultModel`, `isOpenRouterBaseUrl`, and normalize input inside `isNvidiaBaseUrl`.
   * Add optional `AiService({http.Client Function()? httpClientFactory, ModelCatalogService? catalogService})` (keeping zero-arg instantiation intact for existing subclasses) and route `sendMessage`, `sendMessageStream`, `sendTaskMessage`, and `fetchModelCatalog` through it.
   * Normalize `_baseUrl` in `_resolveCompletionsUrl()`, `saveSettings()`, and `init({bool forceReload = false})` (calling `if (forceReload) await prefs.reload();`). Call `await _aiService.init(forceReload: true)` in `OverlayApp._sendTask()`.
   * Keep `AiService.fetchAvailableModels(baseUrl, apiKey)` delegating to `fetchModelCatalog` inside `try/catch` and returning IDs (`[]` on error).
2. **Stateless Reasoning Floor (`_effectiveMaxTokens`):**
   * Keep `_effectiveMaxTokens` stateless without extra `SharedPreferences` keys: return `4096` when `_maxTokens < 4096` and `(_model == nvidiaDefaultModel || _model == openRouterDefaultModel || ModelCatalogService.inferReasoningFromId(_model))`; otherwise return `_maxTokens`. Expose `@visibleForTesting int get effectiveMaxTokensForTest => _effectiveMaxTokens;`.
3. **Streaming, Non-Retry `4xx`, History Rollback, & Secret Scrubbing:**
   * Update `sendMessageStream`: track `lastFinishReason`, maintain a stateful cross-chunk `<think>`/`</think>` tag buffer so split tags (`<thi` + `nk>`) or same-chunk tags strip cleanly, inspect `delta['reasoning']` / `delta['reasoning_content']` counts for `developer.log`, narrow SSE JSON decode `try/catch` to `on FormatException` so non-choice SSE `"error"` payloads surface immediately, close `http.Client` in `try/finally`, roll back the appended user message from `_conversationHistory` on error (trimming `> 20` only on success), and throw provider-agnostic empty-answer messages (referencing `'Max Output Tokens'` when `lastFinishReason == 'length'`).
   * Update `sendMessage`: roll back trailing user message from `activeHistory` (`historyOverride ?? _conversationHistory`) on error and trim `> 20` after completion.
   * Update `sendTaskMessage`: stop retrying when HTTP `statusCode >= 400 && statusCode < 500 && statusCode != 408 && statusCode != 429` (throwing `Exception('API error ($statusCode): ...')` on attempt 1), align `'Max Tokens'` message text to `'Max Output Tokens'`, and scrub `_apiKey` via `McpSecretRedactor.scrubText(..., extraSecrets: ...)` across all HTTP logs and error exceptions in `sendMessage`, `sendMessageStream`, and `sendTaskMessage`.

#### Phase 3: Stateless `ModelLookupSheet` & Screen Wiring (`lib/widgets/model_lookup_sheet.dart`, `lib/screens/settings_screen.dart`, `lib/screens/onboarding_screen.dart`)
1. **`ModelLookupSheet` (`lib/widgets/model_lookup_sheet.dart`):**
   * Static `Future<AiModelInfo?> show(BuildContext context, {required ModelCatalogResult catalog, required String currentModel, required String title, Future<ModelCatalogResult> Function()? onRefresh})` opening via `HubLayout.showAdaptiveSheet` (applying `MediaQuery.viewInsetsOf(context)` padding inside the sheet builder).
   * Header: `title` (`'Select a Free NVIDIA Model'` when NVIDIA, else `'Select a Model'`) + optional Refresh `IconButton` (triggers `onRefresh!()`, preserving prior rows behind an inline retry banner on failure).
   * Controls: Search `TextField`, horizontal scrollable `FilterChip`s (`Free` shown if `catalog.hasPricingMetadata`, `Reasoning` shown if `catalog.hasReasoningMetadata`), compact sort menu (`Lowest Price` if `hasPricingMetadata`, `Largest Context` if `hasContextMetadata`, `A–Z` always; initial sort defaults to `priceAsc` when `hasPricingMetadata`, preserving curated server order on NVIDIA unless sorted, else `alphabetical`).
   * List rows (`ListView.builder` inside `Expanded`): `name` + checkmark on Line 1, distinct `id` + `Wrap` of `MicroMetaPill`s (`FREE` / `$in / $out / 1M` / `Dynamic`, `ctx`, `Reasoning`) on Line 2 using `HubPalette.of(context)`. Empty server catalog shows `"No models returned by this endpoint."`; empty filter match shows `"No matching models"` + `"Clear filters"`.
2. **`SettingsScreen` (`lib/screens/settings_screen.dart`):**
   * Add `OpenRouter` `ActionChip`, add default models to `DeepSeek` and `Groq` chips, wrap multi-field preset updates atomically to prevent concurrent `_autoSave` writes, and clear all three fields consistently on `Custom` (handling blank persistence safely).
   * Rename `'Context Limit (Max Tokens)'` to `'Max Output Tokens'`.
   * Wrap inline OpenRouter helper text (privacy/routing notice + empty-key chat warning) in `ListenableBuilder(listenable: Listenable.merge([_baseUrlController, _apiKeyController]), ...)`.
   * In `_fetchModels`: require only `baseUrl.isNotEmpty`, keep the non-dismissible `showDialog(barrierDismissible: false)` spinner, call `widget.aiService.fetchModelCatalog(baseUrl, apiKey)`, show redacted HTTP error SnackBars (appending key-clear hint on `401`), and open `ModelLookupSheet.show(...)` with `onRefresh` updating `_modelController.text = selected.id` (`_autoSave` persists once). Keep `SettingsScreen`'s scroll body `SingleChildScrollView` + `Column` (`ListView`-free).
3. **`OnboardingScreen` (`lib/screens/onboarding_screen.dart`):**
   * Add `OpenRouter` card (`Icons.alt_route_rounded`) and `'openrouter'` case in `_selectProvider`.
   * Update `_loadAiDefaults()` to hydrate URL and model whenever present (even when `!_aiService.isConfigured`), sync `_selectedProvider` on `_baseUrlController` edits using `AiProviderPreset.detectIdFromBaseUrl`, and gate `API Key` visibility on `!ModelCatalogService.isLocalOrLanBaseUrl(_baseUrlController.text)`.
   * Replace Step 3 `Icons.sync_rounded` with `Icons.manage_search_rounded` (`'Browse & search models'`), open `ModelLookupSheet.show(...)` behind `_isValidating`, and show the inline OpenRouter privacy/key notice when `isOpenRouterBaseUrl` is active.
   * Update `_testAndSave()`: require non-empty `apiKey` when `!ModelCatalogService.isLocalOrLanBaseUrl(baseUrl)` (omitting hidden `_apiKeyController` when saving local/LAN providers), call `await _aiService.fetchModelCatalog(baseUrl, effectiveApiKey)` inside `try/catch`, tolerate `network`/`timeout` `ModelCatalogException`s for local/LAN hosts, accept `200 OK` on keyed OpenRouter `/models/user` even with `0` models (displaying a non-blocking notice via `ScaffoldMessenger`), and show redacted `ModelCatalogException.message` in `_validationError`.

#### Phase 4: Verification & Documentation Sync
* Implement `test/model_catalog_service_test.dart`, expand `test/ai_service_test.dart`, update `_StubFetchAiService` in `test/navigation_back_test.dart`, inject mock-client `AiService` in `test/settings_screen_test.dart`, and synchronize `README.md`, `KNOWLEDGE_BASE.md`, and `docs/KNOWLEDGE_BASE.md`.

### Verification Plan

* **Static Analysis & Linting:** `flutter analyze` (zero warnings or errors across `lib/` and `test/`).
* **Targeted Unit & Widget Tests:**
  * `flutter test test/model_catalog_service_test.dart test/ai_service_test.dart test/settings_screen_test.dart test/navigation_back_test.dart`
* **Full Regression Suite:** `flutter test` (all suites pass without skipped assertions).
* **Automated Widget & Unit Verification Cases:**
  1. `ModelLookupSheet` renders on a `360x640` test viewport with `viewInsets.bottom > 0` and long OpenRouter IDs (`meta-llama/llama-3.3-70b-instruct:free`) with zero `RenderFlex` overflow errors.
  2. `SettingsScreen` retains `find.byType(ListView), findsNothing` in its main scroll body and passes Android Back dismissal from `'Select a Model'` while keeping `Fetch` loading non-poppable.
  3. OpenRouter `openrouter/auto` (`"-1"`) does not match `Free` and sorts after fixed prices; `0.000000005` formats without `$0.00`; sub-`$0.0001` formats as `<$0.0001`.
  4. Blank-key `Fetch` omits `Authorization` and calls `/models`; keyed OpenRouter calls `/models/user`; non-retryable `4xx` responses (excluding `408`/`429`) abort `sendTaskMessage` on attempt 1; and `AiService` redacts `apiKey` across HTTP logs and thrown errors.

---

*Drafted & Remediated with EGM*
