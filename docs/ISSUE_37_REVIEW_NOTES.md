# GitHub Issue #37 EGM Review Decisions & Architectural Notes

> **Issue:** [#37](https://github.com/nozelrosario/private-ai-agent/issues/37)  
> **Plan:** [ISSUE_37_VISUAL_SNAPSHOTS_AND_GOLDEN_SUITE_PLAN.md](./ISSUE_37_VISUAL_SNAPSHOTS_AND_GOLDEN_SUITE_PLAN.md)  
> **Review Protocol:** 5-Stage Elephant-Goldfish Model (`/egm-review` + `/egm-resolve`)

This note preserves the high-signal architectural decisions, privacy/storage trade-offs, and explicitly rejected proposals from the Issue #37 design review for future reference.

---

## 1. Activation, Deactivation & Extra-Data Avoidance Decisions

| Decision | Why It Was Chosen | What It Prevents |
|---|---|---|
| **Default `snapshot_capture_mode` to `'off'`** | Matches `AiService.enableVerbosePromptTrace = false` (`lib/services/ai_service.dart`) and avoids storing third-party screen captures before explicit user opt-in. | Prevents unexpected background CPU/IPC overhead, OS screenshot cooldown interference, and unintended third-party screen captures before `excluded_packages` is configured. |
| **Strict `'off'` mode zero-work invariants** | When `'off'`, `TaskExecutor` skips `takeThumbnailScreenshot()`, uses boolean `clickByText`/`typeText`, allocates zero buffers, and omits all visual/node-dump trace fields. | Eliminates extra MethodChannel overhead and trace JSON bloat whenever Visual Step Snapshots is disabled. |
| **Gate `screen_dump_snapshot` behind `AiService.enableVerbosePromptTrace`** | `TaskHistoryLogger.logTask()` / `readHistory()` rewrites and parses the entire 100-entry `task_history.jsonl` into RAM. | Prevents megabytes of raw accessibility node text from bloating `task_history.jsonl` and `"Copy Trace"` on normal runs. |
| **Store snapshots in `getTemporaryDirectory()/task_snapshots/` (`cacheDir`)** | Android `context.filesDir` (`.../files/`) and Flutter `getApplicationDocumentsDirectory()` (`.../app_flutter/`) are distinct roots; `cacheDir` aligns with transient OS-clearable debug media. | Keeps debug thumbnails isolated from persistent user/agent files in `app_flutter/agent_workspace/captures/` and avoids orphaned cross-directory storage. |
| **Post-LLM `sensitive: true` + `sensitiveValues` suppression** | `params['sensitive'] == true` is emitted *after* LLM selection by `ask_human`; secrets stored in `sensitiveValues` may be typed on later non-`isPassword` steps. | Prevents pre-action frames from leaking `ask_human(sensitive: true)` contexts, multi-step OTPs, password fields (`node.isPassword` before node filtering), `ownPackageName` Step 0, or split-screen `excludedPackages`. |
| **Respect `HitlSettingsService().allowScreenshots`** | `SettingsScreen` documents disabling HITL screenshots *"for text-only privacy"*. | Prevents visual snapshots from silently writing HITL screen images to disk when HITL screenshots are disabled. |

---

## 2. Key Codebase Constraints Surfaced During Review

1. **Wrong-Tap Ring Buffer:** Single-frame buffering loses the mis-tapped screen when failure surfaces 1–3 steps later (`unchangedScreenCount`, `max_steps`, `timeout`, `consecutiveFailures >= 5`). Keeping a bounded per-`runId` 3-frame **compressed JPEG** buffer (cleared on skipped steps, task end, `finally`, HITL suspension, and `isSandboxMode`) resolves this at ~60–150 KB transient heap.
2. **Android `< 11`, `FLAG_SECURE`, & Shared `1100ms` Cooldown:** `AgentAccessibilityService.takeScreenshot()` requires `@RequiresApi(Build.VERSION_CODES.R)` and previously compressed `ARGB_8888` bitmaps on `mainExecutor` without `bitmap.recycle()` or cooldown tracking. Offloading compression to a background `Executor` + `bitmap.recycle()` + shared `SystemClock.elapsedRealtime()` prevents jank and HITL screenshot collisions.
3. **Dual `TaskExecutor` Loops & `'info'` Trace Bug:** `_executeTaskInternal` and `_executeAutonomousRoutineInternal` (`_executeActionCommand`) both emit traces, and routine `'info'` trace entries omit `'status'` (`status == null`). Checking explicit failure statuses (`error`, `failed`, `timeout`, `rejected`) prevents `'info'` entries from triggering false commits.
4. **LLM-First Routers & Single `"action"` Schema:** `SkillRouterService` and `PersonaRouterService` are LLM-first (`keywordCandidate` skips required-parameter skills and extracts zero parameters), and `TaskExecutor` uses a single `"action"` key for both UI actions and `AgentToolRegistry` tools. Offline Golden Regression checks therefore run strictly against zero-HTTP deterministic helpers (`extractExplicitPersona`, parameterless keyword/heuristic matching, `resolveExpandedSteps`, `requiresConfirmation`, `manualParameters` + `defaultValue`).
5. **UI & Isolate Constraints:**
   - `EvaluationWorkbenchScreen` uses `'Switch to New Version'` / `'Save to Library'` labels (not `'Promote Draft'`), resolves drafts via `draftOfSkillId ?? id` / `draftOfPersonaId ?? id`, and needs `TabBar(isScrollable: true)` for 4 tabs.
   - `test/settings_screen_test.dart` asserts `find.byType(ListView) == findsNothing` inside `SettingsScreen`.
   - `AgentRuntimeService._doInit()` (background/Telegram startup) and `lib/overlay_main.dart` (separate isolate) require explicit initialization/reload.

---

## 3. Proposals Explicitly Rejected (Do Not Re-Introduce)

- **Do NOT prune `app_flutter/agent_workspace/captures/`** inside `TaskSnapshotService`: `agent_workspace/` holds user/agent media deliverables (`AgentToolRegistry`, `deliver_media`), not disposable debug logs.
- **Do NOT build a synthetic heuristic offline parameter extractor:** It creates a false test oracle disconnected from `SkillRouterService`'s production LLM parameter extraction.
- **Do NOT add `.nodes.json.gz` sidecars, separate node-tree capture toggles, or per-routine capture overrides:** These duplicate `AiService.enableVerbosePromptTrace` and complicate `AutonomousRoutine` / `TransferBundle` schemas unnecessarily.
- **Do NOT hold persistent uncompressed native `Bitmap` buffers across MethodChannels:** Compress and recycle in Kotlin immediately and hold only small JPEG byte arrays in Dart.
- **Do NOT force raw coordinate gestures (`clickAt`, `swipe`, `scroll`, `Shizuku`) to synthesize target node `Rect` bounds:** Only `clickByTextDetailed` and `typeTextDetailed` resolve `AccessibilityNodeInfo` bounds; `click_at` derives `(x, y)` in Dart with `target_bounds: null`.
