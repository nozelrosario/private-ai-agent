import '../models/agent_persona.dart';
import '../models/agent_tool.dart';
import '../models/custom_skill.dart';
import 'agent_tool_registry.dart';
import 'custom_skill_service.dart';
import 'prompt_context_optimizer.dart';

/// Pure, side-effect-free formatter turning raw accessibility node lists into
/// the exact text dumps consumed by [TaskExecutor] and [EvaluationService].
class ScreenFormatter {
  ScreenFormatter._();

  static const Set<String> _stopWords = {
    'to',
    'and',
    'the',
    'a',
    'in',
    'of',
    'for',
    'on',
    'with',
    'at',
    'by',
    'from',
    'go',
    'turn',
    'open',
  };

  /// Formats [nodes] and optional foreground [packageName] in compressed or
  /// full-detail mode.
  static String formatNodes({
    required List<Map<String, dynamic>> nodes,
    String? packageName,
    String task = '',
    bool compressed = true,
  }) {
    if (nodes.isEmpty) {
      return 'Could not read screen. Make sure accessibility service is enabled.';
    }
    return compressed
        ? formatCompressed(nodes: nodes, packageName: packageName, task: task)
        : formatDetailed(nodes: nodes, packageName: packageName);
  }

  /// Formats [nodes] with full bounds and attributes.
  static String formatDetailed({
    required List<Map<String, dynamic>> nodes,
    String? packageName,
  }) {
    if (nodes.isEmpty) {
      return 'Could not read screen. Make sure accessibility service is enabled.';
    }
    final buffer = StringBuffer();
    if (packageName != null) {
      buffer.writeln('Current app: $packageName');
    }
    buffer.writeln('Screen elements:');

    for (final node in nodes) {
      final index = node['index'];
      final text = (node['text'] ?? '').toString();
      final desc = (node['contentDescription'] ?? '').toString();
      final className = (node['className'] ?? '').toString();
      final isClickable = node['isClickable'] == true;
      final isEditable = node['isEditable'] == true;
      final isScrollable = node['isScrollable'] == true;

      var displayText = text.isNotEmpty ? text : desc;
      if (displayText.isEmpty && !isClickable && !isEditable && !isScrollable) {
        continue;
      }
      if (displayText.length > 200) {
        displayText = '${displayText.substring(0, 200)}...';
      }

      final tags = <String>[];
      if (isClickable) tags.add('clickable');
      if (isEditable) tags.add('editable');
      if (isScrollable) tags.add('scrollable');

      final label = displayText.isNotEmpty ? '"$displayText"' : '(no text)';
      final type = className.isNotEmpty ? '[$className]' : '';
      final tagStr = tags.isNotEmpty ? '{${tags.join(", ")}}' : '';

      var boundsStr = '';
      final rawBounds = node['bounds'];
      if (rawBounds is Map) {
        final left = (rawBounds['left'] as num?)?.toDouble() ?? 0;
        final top = (rawBounds['top'] as num?)?.toDouble() ?? 0;
        final right = (rawBounds['right'] as num?)?.toDouble() ?? 0;
        final bottom = (rawBounds['bottom'] as num?)?.toDouble() ?? 0;
        final centerX = (left + right) / 2;
        final centerY = (top + bottom) / 2;
        boundsStr =
            ' bounds:[${rawBounds['left']},${rawBounds['top']},${rawBounds['right']},${rawBounds['bottom']}] center:(${centerX.round()},${centerY.round()})';
      }

      buffer.writeln('  [$index] $type $label $tagStr$boundsStr');
    }
    return buffer.toString();
  }

  /// Formats [nodes] into the token-compressed representation highlighting
  /// keywords from [task].
  static String formatCompressed({
    required List<Map<String, dynamic>> nodes,
    String? packageName,
    String task = '',
  }) {
    if (nodes.isEmpty) {
      return 'Could not read screen. Make sure accessibility service is enabled.';
    }

    final buffer = StringBuffer();
    if (packageName != null) {
      buffer.writeln('APP: $packageName');
    }

    final keywords = task
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s]'), '')
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty && !_stopWords.contains(w))
        .toList();

    for (final node in nodes) {
      final index = node['index'];
      final text = (node['text'] ?? '').toString();
      final desc = (node['contentDescription'] ?? '').toString();
      final className = (node['className'] ?? '').toString();
      final isClickable = node['isClickable'] == true;
      final isEditable = node['isEditable'] == true;
      final isScrollable = node['isScrollable'] == true;

      var displayText = text.isNotEmpty ? text : desc;
      final lowerText = displayText.toLowerCase();

      if (lowerText.contains('battery') ||
          lowerText.contains('percent') ||
          lowerText.contains('do not disturb') ||
          lowerText.contains('three bars') ||
          lowerText == '🛑 stop macro' ||
          lowerText == 'stop macro' ||
          RegExp(r'^\d{1,2}:\d{2}$').hasMatch(lowerText)) {
        continue;
      }

      if (displayText.isEmpty && !isClickable && !isEditable && !isScrollable) {
        continue;
      }

      if (displayText.length > 50) {
        displayText = '${displayText.substring(0, 50)}...';
      }

      final tags = <String>[];
      if (isClickable) tags.add('tap');
      if (isEditable) tags.add('edit');
      if (isScrollable) tags.add('scroll');

      var type = className.split('.').last;
      if (type == 'TextView') {
        type = 'text';
      } else if (type == 'Button') {
        type = 'btn';
      } else if (type == 'Switch') {
        type = 'toggle';
      } else if (type == 'ImageView') {
        type = 'img';
      } else if (type == 'EditText') {
        type = 'input';
      } else if (type == 'FrameLayout' || type == 'LinearLayout') {
        type = 'view';
      } else {
        type = type.toLowerCase();
      }

      final label = displayText.isNotEmpty ? '"$displayText"' : '';
      final tagStr = tags.isNotEmpty ? '[${tags.join(",")}]' : '';

      var isTarget = false;
      if (displayText.isNotEmpty) {
        for (final kw in keywords) {
          if (lowerText.contains(kw)) {
            isTarget = true;
            break;
          }
        }
      }

      final targetMark = isTarget ? '*' : '';

      var boundsStr = '';
      final rawBounds = node['bounds'];
      if (rawBounds is Map) {
        final left = (rawBounds['left'] as num?)?.toDouble() ?? 0;
        final top = (rawBounds['top'] as num?)?.toDouble() ?? 0;
        final right = (rawBounds['right'] as num?)?.toDouble() ?? 0;
        final bottom = (rawBounds['bottom'] as num?)?.toDouble() ?? 0;
        final centerX = (left + right) / 2;
        final centerY = (top + bottom) / 2;
        boundsStr = ' center:(${centerX.round()},${centerY.round()})';
      }

      buffer.writeln(
        '[$index]$targetMark $type $label $tagStr$boundsStr'
            .trim()
            .replaceAll(RegExp(r'\s+'), ' '),
      );
    }

    return buffer.toString();
  }

  /// Produces a bounded, sensitive-redacted snapshot of [nodes] for
  /// `AiService.enableVerbosePromptTrace` step debugging and golden fixture
  /// extraction. Caps at [maxNodes] nodes, [maxFieldChars] per string field,
  /// and [maxBytes] total serialized UTF-8 bytes.
  static List<Map<String, dynamic>> boundNodesSnapshot(
    List<Map<String, dynamic>> nodes, {
    List<String> sensitiveValues = const [],
    int maxNodes = 60,
    int maxFieldChars = 120,
    int maxBytes = 8192,
  }) {
    String scrub(String raw) {
      var out = raw;
      for (final secret in sensitiveValues) {
        if (secret.isNotEmpty) {
          out = out.replaceAll(secret, '[REDACTED]');
        }
      }
      if (out.length > maxFieldChars) {
        out = '${out.substring(0, maxFieldChars)}...';
      }
      return out;
    }

    final result = <Map<String, dynamic>>[];
    var estimatedBytes = 2; // '[' and ']'
    for (final raw in nodes) {
      if (result.length >= maxNodes) break;
      final item = <String, dynamic>{
        if (raw['index'] != null) 'index': raw['index'],
        'text': scrub((raw['text'] ?? '').toString()),
        'contentDescription': scrub((raw['contentDescription'] ?? '').toString()),
        'className': scrub((raw['className'] ?? '').toString()),
        if ((raw['viewId'] ?? '').toString().isNotEmpty)
          'viewId': scrub(raw['viewId'].toString()),
        'isClickable': raw['isClickable'] == true,
        'isEditable': raw['isEditable'] == true,
        'isScrollable': raw['isScrollable'] == true,
        if (raw['bounds'] is Map)
          'bounds': Map<String, dynamic>.from(raw['bounds'] as Map),
      };
      final approxCost = 90 +
          (item['text'] as String).length +
          (item['contentDescription'] as String).length +
          (item['className'] as String).length +
          ((item['viewId'] as String?)?.length ?? 0);
      if (estimatedBytes + approxCost > maxBytes) break;
      estimatedBytes += approxCost;
      result.add(item);
    }
    return result;
  }
}

/// Shared prompt construction helpers for [TaskExecutor] and
/// [EvaluationService] single-step LLM evaluation.
class TaskPromptBuilder {
  TaskPromptBuilder._();

  static const String baseTaskSystemPrompt = '''
You are a phone automation agent. You are given a TASK and the current SCREEN content.
You must decide what single action to take next to accomplish the task.

Respond with ONLY a JSON object (no markdown, no code fences):
{
  "action": "action_name",
  "params": {"key": "value"},
  "reasoning": "why you chose this action",
  "is_complete": false,
  "final_response": "optional full answer or extracted text for the user when completing an informational task"
}

Available actions:
- click_text: {"text": "exact text to click"} - Click an element by its visible text
- click_at: {"x": 540, "y": 960} - Click at screen coordinates (use bounds from screen dump)
- type_text: {"text": "hello", "field_hint": "optional hint"} - Type into the focused/first edit field
- press_enter: {} - Press the Enter/Search key on the keyboard to submit a search/form
- scroll: {"direction": "down"} - Scroll down/up on the current view
- swipe: {"startX": 540, "startY": 2000, "endX": 540, "endY": 500} - Swipe from start to end coordinates (e.g. open app drawer, navigate carousels)
- press_back: {} - Press the back button
- press_home: {} - Press the home button
- open_app: {"app_name": "WhatsApp"} - Open an app
- lock_screen: {} - Lock the phone screen (ONLY use when the user deliberately asks to lock the phone)
- wait: {} - Wait a moment for content to load
- done: {} - Task is complete

Rules:
- FIRST evaluate whether any MCP EXTERNAL TOOL (`mcp__*`, resources, prompts) or NATIVE TOOL listed below can fulfill the task directly; prefer direct tool calls over UI tapping or Chrome/Google web search.
- You will receive a TEXT DUMP of the accessibility tree containing exact text strings and center coordinates for on-screen navigation.
- Use the text dump whenever UI interaction is needed. If the element does not have text, use `click_at` with the coordinates provided in the text dump; otherwise prefer `click_text`.
- When typing in a search box, you MUST click it first, wait a step, and THEN type.
- After typing a search query, use `press_enter` once. If the screen does not change, click the exact visible suggestion text. Do not repeat the same submit action more than twice.
- Never scroll or swipe more than three times in a row. After three scrolls, choose the best visible result or take a different action instead of continuing to browse indefinitely.
- Set is_complete=true ONLY when the task is fully done.
- Once a message has been typed and Send is clicked, NEVER click Send or a Voice/Mic button again — immediately return {"action": "done", "is_complete": true}.
- When finishing an informational/reading task (e.g., summarizing messages, reading emails, returning live MCP tool results, checking values on screen), include the complete extracted details in "final_response".
- If you need to find something by scrolling, scroll and then check the screen again.
- ONLY when NO NATIVE or MCP EXTERNAL TOOL covers the request, and a requested app cannot be found after a couple of scrolls, open Chrome or Google to search on the web as a last resort.
- If stuck after 3 attempts, set is_complete=true and explain in reasoning.
- Keep reasoning very brief (1 sentence)
''';

  /// Builds the full system prompt with the static core prefix first (for
  /// provider-side prompt prefix caching), followed by scoped tool registry
  /// definitions, MCP briefing, and optional HITL tool directives.
  static String buildTaskSystemPrompt({
    required AgentToolRegistry toolRegistry,
    required TaskOriginContext origin,
    AgentPersona? persona,
    TaskToolScope? toolScope,
    bool includeNotifyUser = false,
    bool includeAskHuman = false,
    String? hitlChannelLabel,
  }) {
    final buf = StringBuffer(baseTaskSystemPrompt);
    buf.writeln();
    buf.writeln(
      toolRegistry.buildTaskLoopToolsPrompt(
        origin: origin,
        persona: persona,
        scope: toolScope,
      ),
    );
    if (persona != null &&
        toolRegistry.hasEligibleMcpCapabilities(
          persona: persona,
          origin: origin,
          scope: toolScope,
        )) {
      buf.writeln();
      buf.writeln('PERSONA MCP PRIORITY BRIEFING ("${persona.name}"):');
      buf.writeln(
        '- Active persona "${persona.name}" has external MCP tools enabled above. ALWAYS check matching `mcp__*` tools FIRST before opening Chrome/Google Search or tapping UI.',
      );
      if (persona.mcpUsageGuidance != null &&
          persona.mcpUsageGuidance!.trim().isNotEmpty) {
        buf.writeln(
          '- Custom MCP usage guidance: ${persona.mcpUsageGuidance!.trim()}',
        );
      }
    }
    if (!includeNotifyUser && !includeAskHuman) {
      return buf.toString();
    }
    final channelDesc = hitlChannelLabel ?? origin.channelLabel;
    buf.writeln('\nHUMAN-IN-THE-LOOP TOOLS (Channel: $channelDesc):');
    if (includeNotifyUser) {
      buf.writeln(
        '- notify_user: {"message": "concise status update", "include_screenshot": false} - Send a non-blocking update to the user and immediately continue working (do not wait for a reply).',
      );
    }
    if (includeAskHuman) {
      buf.writeln(
        '- ask_human: {"question": "clear question for user", "input_type": "confirm|choice|text", "options": ["Option A", "Option B"], "include_screenshot": true, "sensitive": false} - Pause execution and wait for user approval, missing info, CAPTCHA/2FA/OTP (set "sensitive": true for OTP/passwords/secret codes so values are redacted from logs/memory), or a choice. Set is_complete=false when calling ask_human.',
      );
    }
    buf.writeln(
      'HITL Rules:\n'
      '- Only call ask_human when genuinely blocked, facing ambiguity, missing required details/2FA, or before high-risk irreversible actions (purchases, deletions, unfamiliar recipients).\n'
      '- When ask_human returns HUMAN REPLY, act immediately on the provided answer on your next step.',
    );
    return buf.toString();
  }

  /// Formats a Skill recipe checklist block for LLM step prompting.
  static String buildRecipeDirective({
    required CustomSkill activeRecipe,
    required List<ResolvedRecipeStep> expandedRecipeSteps,
    required int recipeStepIndex,
  }) {
    if (expandedRecipeSteps.isEmpty) return '';

    final checklist = StringBuffer();
    for (var i = 0; i < expandedRecipeSteps.length; i++) {
      final s = expandedRecipeSteps[i];
      final marker = i < recipeStepIndex
          ? '[DONE]'
          : (i == recipeStepIndex ? '[CURRENT]' : '[PENDING]');
      checklist.writeln('  $marker ${i + 1}. ${s.applyParameters(s.step.instruction)}');
    }

    if (recipeStepIndex >= expandedRecipeSteps.length) {
      return '''
ACTIVE SKILL RECIPE "${activeRecipe.name}" COMPLETE:
All ${expandedRecipeSteps.length} planned steps have already been executed:
$checklist
COMPLETION RULES:
- Inspect EXECUTED ACTIONS SO FAR and CURRENT SCREEN TEXT DUMP.
- If the requested action (such as sending a message or toggling a setting) has already succeeded on screen, DO NOT click Send, Submit, Voice, or Mic buttons again.
- Immediately return {"action": "done", "is_complete": true, "reasoning": "All recipe steps completed."} (and include "final_response" if extracting screen information).
''';
    }

    final resolvedStep = expandedRecipeSteps[recipeStepIndex];
    final currentRecipeStep = resolvedStep.step;
    final instruction = resolvedStep.applyParameters(currentRecipeStep.instruction);
    final subSkillNote = resolvedStep.isFromSubSkill
        ? ' (from referenced skill "${resolvedStep.sourceSkillName}")'
        : '';
    final isLastStep = recipeStepIndex == expandedRecipeSteps.length - 1;
    final hintLine = currentRecipeStep.expectedElementHint != null
        ? 'HINT ELEMENT: "${resolvedStep.applyParameters(currentRecipeStep.expectedElementHint!)}"\n'
        : '';
    final actionLine = currentRecipeStep.actionTypeHint != null
        ? 'SUGGESTED ACTION TYPE: ${currentRecipeStep.actionTypeHint}\n'
        : '';

    return '''
ACTIVE SKILL RECIPE: "${activeRecipe.name}"$subSkillNote
RECIPE CHECKLIST:
$checklist${isLastStep ? 'FINAL ' : ''}RECIPE TARGET STEP (${recipeStepIndex + 1}/${expandedRecipeSteps.length}): $instruction
$hintLine${actionLine}Focus on accomplishing Step ${recipeStepIndex + 1}. If the screen shows the overall task was already completed by an earlier step (e.g. message already sent), return action="done" with is_complete=true instead of repeating clicks.${isLastStep ? ' This is the FINAL step: once accomplished, set is_complete=true or finish immediately without clicking Send/Voice/Mic again.' : ''}
''';
  }

  /// Builds the per-step user prompt fed to the LLM in both live tasks and
  /// frozen-screen regression checks.
  static String buildStepUserPrompt({
    required String userGoal,
    required String screenContent,
    required int stepNumber,
    required int maxSteps,
    String personaModifier = '',
    String triggerContextBlock = '',
    String memoryBlock = '',
    String recipeDirective = '',
    List<String> executedActionHistory = const [],
    String? previousActionResult,
    String failureHint = '',
  }) {
    final historyBlock = executedActionHistory.isNotEmpty
        ? '\nEXECUTED ACTIONS SO FAR:\n${executedActionHistory.skip(executedActionHistory.length > 6 ? executedActionHistory.length - 6 : 0).join('\n')}\n'
        : '';
    final prevResultStr =
        previousActionResult != null && previousActionResult.isNotEmpty
            ? '\nPREVIOUS ACTION RESULT: $previousActionResult\n'
            : '';

    return '''TASK: $userGoal
$triggerContextBlock$personaModifier$memoryBlock$recipeDirective$historyBlock
CURRENT SCREEN TEXT DUMP:
$screenContent$prevResultStr$failureHint
Step $stepNumber/$maxSteps. Look at the text dump and coordinates. What is the next action?''';
  }

  /// Formats [AgentPersona.systemPromptModifier] consistently for prompts.
  static String formatPersonaModifier(AgentPersona persona) {
    final trimmed = persona.systemPromptModifier.trim();
    if (trimmed.isEmpty) return '';
    return '\nPERSONA INSTRUCTIONS (${persona.name}):\n$trimmed\n';
  }
}
