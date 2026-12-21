import 'dart:convert';
import '../models/agent_persona.dart';
import '../models/agent_tool.dart';
import '../models/autonomous_routine.dart';
import '../models/custom_skill.dart';
import '../models/golden_test.dart';
import '../models/mcp_server.dart';
import '../models/routine_trigger.dart';
import 'agent_tool_registry.dart';
import 'ai_service.dart';
import 'app_launcher_service.dart';
import 'custom_skill_service.dart';
import 'mcp_server_service.dart';
import 'persona_memory_service.dart';
import 'persona_router_service.dart';
import 'persona_service.dart';
import 'screen_automation_service.dart';
import 'shizuku_service.dart';
import 'skill_router_service.dart';
import 'task_prompt_builder.dart';
import 'trigger_registry.dart';

class DiffFieldItem {
  final String label;
  final String before;
  final String after;
  final bool isChanged;

  const DiffFieldItem({
    required this.label,
    required this.before,
    required this.after,
    required this.isChanged,
  });
}

class DiffEntryItem {
  final String title;
  final String status; // 'added' | 'removed' | 'modified' | 'unchanged'
  final String? beforeText;
  final String? afterText;
  final String? badge;

  const DiffEntryItem({
    required this.title,
    required this.status,
    this.beforeText,
    this.afterText,
    this.badge,
  });
}

class EvaluationDiffResult {
  final List<DiffFieldItem> fields;
  final List<DiffEntryItem> secondaryItems; // Parameters or Assigned Skills
  final List<DiffEntryItem> steps; // RecipeSteps (skills only)
  final List<String> highlights;

  const EvaluationDiffResult({
    required this.fields,
    this.secondaryItems = const [],
    this.steps = const [],
    this.highlights = const [],
  });
}

class SkillSimulationSnapshot {
  final CustomSkill skill;
  final bool matched;
  final double confidence;
  final String matchSource;
  final Map<String, String> extractedParameters;
  final List<ResolvedRecipeStep> expandedSteps;
  final List<String> expansionWarnings;
  final String? note;

  const SkillSimulationSnapshot({
    required this.skill,
    required this.matched,
    required this.confidence,
    required this.matchSource,
    required this.extractedParameters,
    required this.expandedSteps,
    this.expansionWarnings = const [],
    this.note,
  });
}

class SkillDryRunComparison {
  final String testPrompt;
  final SkillSimulationSnapshot? original;
  final SkillSimulationSnapshot candidate;

  const SkillDryRunComparison({
    required this.testPrompt,
    this.original,
    required this.candidate,
  });
}

class PersonaSimulationSnapshot {
  final AgentPersona persona;
  final SkillMatchResult? routedSkill;
  final String? responsePreview;
  final String? note;

  const PersonaSimulationSnapshot({
    required this.persona,
    this.routedSkill,
    this.responsePreview,
    this.note,
  });
}

class PersonaDryRunComparison {
  final String testPrompt;
  final PersonaSimulationSnapshot? original;
  final PersonaSimulationSnapshot candidate;

  const PersonaDryRunComparison({
    required this.testPrompt,
    this.original,
    required this.candidate,
  });
}

class EvaluationService {
  final AiService _aiService;
  final CustomSkillService _skillService;
  final PersonaMemoryService _memoryService;
  final PersonaService _personaService;

  EvaluationService(
    this._aiService, {
    CustomSkillService? skillService,
    PersonaMemoryService? memoryService,
    PersonaService? personaService,
  })  : _skillService = skillService ?? CustomSkillService(),
        _memoryService = memoryService ?? PersonaMemoryService(),
        _personaService = personaService ?? PersonaService();

  /// Computes a structured comparison between [original] (nullable for new skills)
  /// and [candidate].
  EvaluationDiffResult computeSkillDiff(
    CustomSkill? original,
    CustomSkill candidate,
  ) {
    final fields = <DiffFieldItem>[
      _fieldDiff('Name', original?.name ?? '(New)', candidate.name),
      _fieldDiff('Category', original?.category ?? '—', candidate.category),
      _fieldDiff(
          'Description', original?.description ?? '—', candidate.description),
      _fieldDiff(
        'Trigger Keywords',
        original?.triggerKeywords.join(', ') ?? '—',
        candidate.triggerKeywords.join(', '),
      ),
    ];

    final paramItems = _diffParameters(
      original?.parameters ?? const [],
      candidate.parameters,
    );
    final stepItems = _diffSteps(
      original?.steps ?? const [],
      candidate.steps,
    );

    final highlights = <String>[];
    if (original == null) {
      highlights.add(
        'New skill: ${candidate.parameters.length} parameters, ${candidate.steps.length} steps',
      );
    } else {
      final origConfirmCount =
          original.steps.where((s) => s.requiresConfirmation).length;
      final candConfirmCount =
          candidate.steps.where((s) => s.requiresConfirmation).length;
      if (candConfirmCount > origConfirmCount) {
        highlights.add(
            '+${candConfirmCount - origConfirmCount} safety confirmation gate(s)');
      }
      final addedParams =
          paramItems.where((p) => p.status == 'added').length;
      if (addedParams > 0) {
        highlights.add('+$addedParams new parameter(s)');
      }
      final stepDiffCount =
          stepItems.where((s) => s.status != 'unchanged').length;
      if (stepDiffCount > 0) {
        highlights.add('$stepDiffCount step change(s)');
      }
      final subSkillCount =
          candidate.steps.where((s) => s.isComposableReference).length;
      if (subSkillCount > 0) {
        highlights.add('Reuses $subSkillCount sub-skill step(s)');
      }
    }

    return EvaluationDiffResult(
      fields: fields,
      secondaryItems: paramItems,
      steps: stepItems,
      highlights: highlights,
    );
  }

  EvaluationDiffResult computePersonaDiff(
    AgentPersona? original,
    AgentPersona candidate, {
    List<CustomSkill>? availableSkills,
  }) {
    final skills = availableSkills ??
        _skillService.getAllSkills(includeDisabled: true, includeDrafts: true);
    final skillNameById = {for (final s in skills) s.id: s.name};

    final fields = <DiffFieldItem>[
      _fieldDiff('Name', original?.name ?? '(New)', candidate.name),
      _fieldDiff(
          'Description', original?.description ?? '—', candidate.description),
      _fieldDiff(
        'System Prompt',
        original?.systemPromptModifier ?? '—',
        candidate.systemPromptModifier,
      ),
      _fieldDiff(
        'Temperature',
        original?.temperatureOverride?.toStringAsFixed(1) ?? 'Default',
        candidate.temperatureOverride?.toStringAsFixed(1) ?? 'Default',
      ),
      _fieldDiff(
        'Memory',
        original == null
            ? '—'
            : (original.memoryConfig.enabled
                ? 'On (${original.memoryConfig.maxPromptChars} chars)'
                : 'Off'),
        candidate.memoryConfig.enabled
            ? 'On (${candidate.memoryConfig.maxPromptChars} chars)'
            : 'Off',
      ),
      _fieldDiff(
        'MCP Scope',
        original == null
            ? '—'
            : _formatPersonaMcpScope(original),
        _formatPersonaMcpScope(candidate),
      ),
      _fieldDiff(
        'MCP Usage Guidance',
        original?.mcpUsageGuidance ?? '—',
        candidate.mcpUsageGuidance ?? '—',
      ),
    ];

    final origSet = original?.assignedSkillIds.toSet() ?? <String>{};
    final candSet = candidate.assignedSkillIds.toSet();
    final allIds = {...origSet, ...candSet}.toList();

    final skillItems = <DiffEntryItem>[];
    for (final id in allIds) {
      final inOrig = origSet.contains(id);
      final inCand = candSet.contains(id);
      final label = skillNameById[id] ?? id;
      if (inCand && !inOrig) {
        skillItems.add(DiffEntryItem(
          title: label,
          status: 'added',
          afterText: id,
          badge: 'ADDED',
        ));
      } else if (!inCand && inOrig) {
        skillItems.add(DiffEntryItem(
          title: label,
          status: 'removed',
          beforeText: id,
          badge: 'REMOVED',
        ));
      } else {
        skillItems.add(DiffEntryItem(
          title: label,
          status: 'unchanged',
          afterText: id,
          badge: 'KEPT',
        ));
      }
    }

    final highlights = <String>[];
    if (original == null) {
      highlights.add('${candidate.assignedSkillIds.length} scoped skill(s)');
    } else {
      final added = skillItems.where((i) => i.status == 'added').length;
      final removed = skillItems.where((i) => i.status == 'removed').length;
      if (added > 0) highlights.add('+$added skill(s) scoped');
      if (removed > 0) highlights.add('-$removed skill(s) removed');
      if (original.systemPromptModifier != candidate.systemPromptModifier) {
        highlights.add('System prompt updated');
      }
      if (original.temperatureOverride != candidate.temperatureOverride) {
        highlights.add(
          'Temperature ${original.temperatureOverride?.toStringAsFixed(1) ?? "Default"} → ${candidate.temperatureOverride?.toStringAsFixed(1) ?? "Default"}',
        );
      }
      if (original.memoryConfig != candidate.memoryConfig) {
        highlights.add('Memory guardrails updated');
      }
      if (_formatPersonaMcpScope(original) != _formatPersonaMcpScope(candidate)) {
        highlights.add('MCP server/tool scoping updated');
      }
    }

    return EvaluationDiffResult(
      fields: fields,
      secondaryItems: skillItems,
      highlights: highlights,
    );
  }

  static String _formatPersonaMcpScope(AgentPersona persona) {
    switch (persona.mcpScopeMode) {
      case McpPersonaScopeMode.none:
        return 'None (Disabled)';
      case McpPersonaScopeMode.inheritGlobal:
        return 'Inherit Global';
      case McpPersonaScopeMode.custom:
        final servers = persona.allowedMcpServerIds?.length ?? 0;
        final tools = persona.allowedMcpTools?.length ?? 0;
        return 'Custom ($servers server(s), $tools tool override(s))';
    }
  }

  /// Dry-runs a sample prompt against [original] (if present) and [candidate]
  /// without executing any device UI actions.
  Future<SkillDryRunComparison> simulateSkillDryRun({
    required String testPrompt,
    required CustomSkill candidate,
    CustomSkill? original,
    Map<String, String>? manualFallbackParams,
  }) async {
    final candidateSnapshot = await _simulateSingleSkill(
      testPrompt: testPrompt,
      skill: candidate,
      manualFallbackParams: manualFallbackParams,
    );
    final originalSnapshot = original != null
        ? await _simulateSingleSkill(
            testPrompt: testPrompt,
            skill: original,
            manualFallbackParams: manualFallbackParams,
          )
        : null;

    return SkillDryRunComparison(
      testPrompt: testPrompt,
      original: originalSnapshot,
      candidate: candidateSnapshot,
    );
  }

  Future<SkillSimulationSnapshot> _simulateSingleSkill({
    required String testPrompt,
    required CustomSkill skill,
    Map<String, String>? manualFallbackParams,
  }) async {
    SkillMatchResult? match;
    String? note;

    if (_aiService.isConfigured) {
      try {
        final router = SkillRouterService(_aiService);
        match = await router.routeTaskWithSkills(testPrompt, [skill]);
      } catch (e) {
        note = 'Router error: $e';
      }
    } else {
      note =
          'API key not configured — showing expanded steps using default/preview parameters.';
    }

    final extracted = <String, String>{
      if (manualFallbackParams != null) ...manualFallbackParams,
      ...?match?.extractedParameters,
    };
    for (final param in skill.parameters) {
      if (!extracted.containsKey(param.name)) {
        extracted[param.name] =
            param.defaultValue ?? '{${param.name}}';
      }
    }

    final expansion = _skillService.resolveExpandedSteps(
      skill,
      parameters: extracted,
    );

    return SkillSimulationSnapshot(
      skill: skill,
      matched: match != null,
      confidence: match?.confidence ?? 0.0,
      matchSource: match?.matchSource ?? 'direct_preview',
      extractedParameters: extracted,
      expandedSteps: expansion.steps,
      expansionWarnings: expansion.warnings,
      note: note,
    );
  }

  /// Dry-runs a sample prompt against [original] and [candidate] Personas,
  /// evaluating both skill scoping and simulated LLM persona response.
  Future<PersonaDryRunComparison> simulatePersonaDryRun({
    required String testPrompt,
    required AgentPersona candidate,
    AgentPersona? original,
    List<CustomSkill>? extraSkills,
  }) async {
    final candSnap = await _simulateSinglePersona(
      testPrompt: testPrompt,
      persona: candidate,
      extraSkills: extraSkills,
    );
    final origSnap = original != null
        ? await _simulateSinglePersona(
            testPrompt: testPrompt,
            persona: original,
            extraSkills: extraSkills,
          )
        : null;

    return PersonaDryRunComparison(
      testPrompt: testPrompt,
      original: origSnap,
      candidate: candSnap,
    );
  }

  Future<PersonaSimulationSnapshot> _simulateSinglePersona({
    required String testPrompt,
    required AgentPersona persona,
    List<CustomSkill>? extraSkills,
  }) async {
    final pool = <CustomSkill>[
      ..._skillService.getSkillsByIds(
        persona.assignedSkillIds,
        includeDisabled: false,
        includeDrafts: false,
      ),
      if (extraSkills != null)
        ...extraSkills.where((s) => persona.assignedSkillIds.contains(s.id)),
    ];

    // Deduplicate by ID
    final uniqueById = <String, CustomSkill>{};
    for (final s in pool) {
      uniqueById[s.id] = s;
    }

    SkillMatchResult? routed;
    String? preview;
    String? note;

    if (!_aiService.isConfigured) {
      note = 'API key not configured — configure API key in Settings to run live LLM simulation.';
      return PersonaSimulationSnapshot(
        persona: persona,
        routedSkill: null,
        responsePreview: null,
        note: note,
      );
    }

    try {
      final router = SkillRouterService(_aiService);
      routed = await router.routeTaskWithSkills(
        testPrompt,
        uniqueById.values.toList(),
        temperatureOverride: persona.temperatureOverride,
      );
    } catch (e) {
      note = 'Routing failed: $e';
    }

    try {
      final memoryLookupPersona = persona.isDraft &&
              persona.draftOfPersonaId != null
          ? persona.copyWith(id: persona.draftOfPersonaId)
          : persona;
      final memoryBlock = await _memoryService.buildPromptContext(
        memoryLookupPersona,
        queryText: testPrompt,
      );
      final sysPrompt = '''
You are acting as the "${persona.name}" Android assistant persona.
${persona.description}
${persona.systemPromptModifier.isNotEmpty ? 'PERSONA INSTRUCTIONS:\n${persona.systemPromptModifier}' : ''}
${memoryBlock.isNotEmpty ? memoryBlock : ''}
Briefly describe (in 2-4 sentences) how you would handle or respond to the user request below, respecting your persona constraints and safety rules.
''';
      final aiResp = await _aiService.sendTaskMessage(
        sysPrompt,
        'USER REQUEST: "$testPrompt"\nMATCHED SKILL: ${routed?.skill.name ?? "None (general reasoning)"}',
        temperatureOverride: persona.temperatureOverride,
        minMaxTokens: 1024,
      );
      preview = aiResp.content;
    } catch (e) {
      note = note ?? 'Preview failed: $e';
    }

    return PersonaSimulationSnapshot(
      persona: persona,
      routedSkill: routed,
      responsePreview: preview,
      note: note,
    );
  }

  DiffFieldItem _fieldDiff(String label, String before, String after) {
    return DiffFieldItem(
      label: label,
      before: before,
      after: after,
      isChanged: before.trim() != after.trim(),
    );
  }

  List<DiffEntryItem> _diffParameters(
    List<SkillParameter> before,
    List<SkillParameter> after,
  ) {
    final beforeByName = {for (final p in before) p.name: p};
    final afterByName = {for (final p in after) p.name: p};
    final allNames = {...beforeByName.keys, ...afterByName.keys};

    String summarize(SkillParameter p) =>
        '${p.type} • ${p.isRequired ? "Required" : "Optional"}${p.defaultValue != null ? " (default: ${p.defaultValue})" : ""} — ${p.description}';

    final result = <DiffEntryItem>[];
    for (final name in allNames) {
      final b = beforeByName[name];
      final a = afterByName[name];
      if (b == null && a != null) {
        result.add(DiffEntryItem(
          title: '{$name}',
          status: 'added',
          afterText: summarize(a),
          badge: 'ADDED',
        ));
      } else if (b != null && a == null) {
        result.add(DiffEntryItem(
          title: '{$name}',
          status: 'removed',
          beforeText: summarize(b),
          badge: 'REMOVED',
        ));
      } else if (b != null && a != null) {
        final bSum = summarize(b);
        final aSum = summarize(a);
        result.add(DiffEntryItem(
          title: '{$name}',
          status: bSum == aSum ? 'unchanged' : 'modified',
          beforeText: bSum,
          afterText: aSum,
          badge: bSum == aSum ? 'KEPT' : 'UPDATED',
        ));
      }
    }
    return result;
  }

  List<DiffEntryItem> _diffSteps(
    List<RecipeStep> before,
    List<RecipeStep> after,
  ) {
    final maxLen = before.length > after.length ? before.length : after.length;
    final result = <DiffEntryItem>[];

    String formatStep(RecipeStep s) {
      final extras = <String>[];
      if (s.actionTypeHint != null) extras.add(s.actionTypeHint!);
      if (s.isComposableReference) extras.add('ref:${s.referencedSkillId}');
      if (s.requiresConfirmation) extras.add('confirm');
      return '${s.instruction}${extras.isNotEmpty ? " [${extras.join(', ')}]" : ""}';
    }

    for (int i = 0; i < maxLen; i++) {
      final b = i < before.length ? before[i] : null;
      final a = i < after.length ? after[i] : null;

      if (b == null && a != null) {
        result.add(DiffEntryItem(
          title: 'Step ${i + 1}',
          status: 'added',
          afterText: formatStep(a),
          badge: a.requiresConfirmation ? 'ADDED • CONFIRM' : 'ADDED',
        ));
      } else if (b != null && a == null) {
        result.add(DiffEntryItem(
          title: 'Step ${i + 1}',
          status: 'removed',
          beforeText: formatStep(b),
          badge: 'REMOVED',
        ));
      } else if (b != null && a != null) {
        final bText = formatStep(b);
        final aText = formatStep(a);
        result.add(DiffEntryItem(
          title: 'Step ${i + 1}',
          status: bText == aText ? 'unchanged' : 'modified',
          beforeText: bText,
          afterText: aText,
          badge: bText == aText ? 'UNCHANGED' : 'MODIFIED',
        ));
      }
    }
    return result;
  }

  /// Synchronous zero-HTTP deterministic pass across [cases] for pre-save / offline checks.
  GoldenSuiteRunResult runOfflineDeterministicSuite({
    required GoldenTargetType targetType,
    required dynamic candidate,
    dynamic original,
    required List<GoldenTestCase> cases,
  }) {
    final results = <GoldenCaseResult>[];
    for (final c in cases) {
      results.add(
        _evaluateCaseOfflineOnly(
          targetType: targetType,
          candidate: candidate,
          original: original,
          testCase: c,
        ),
      );
    }
    return GoldenSuiteRunResult(
      executedAt: DateTime.now(),
      includeLlmChecks: false,
      cancelled: false,
      hasOriginalBaseline: original != null,
      caseResults: results,
    );
  }

  /// Runs the hybrid Golden Regression Suite (Offline Deterministic + optional LLM Single-Step).
  Future<GoldenSuiteRunResult> runGoldenRegressionSuite({
    required GoldenTargetType targetType,
    required dynamic candidate,
    dynamic original,
    required List<GoldenTestCase> cases,
    bool includeLlmChecks = false,
    CancellationToken? cancelToken,
  }) async {
    final results = <GoldenCaseResult>[];
    bool cancelled = false;

    for (final c in cases) {
      if (cancelToken?.isCancelled == true) {
        cancelled = true;
        break;
      }

      if (!c.isEnabled) {
        results.add(
          GoldenCaseResult(
            testCase: c,
            hasOriginalBaseline: original != null,
            originalPassed: original != null,
            candidatePassed: true,
            offlinePassed: true,
            verdict: GoldenCaseVerdict.skipped,
            llmNote: 'Disabled',
          ),
        );
        continue;
      }

      final candOffline = _evaluateOfflineSide(
        targetType: targetType,
        evaluatedTarget: candidate,
        testCase: c,
      );
      final origOffline = original != null
          ? _evaluateOfflineSide(
              targetType: targetType,
              evaluatedTarget: original,
              testCase: c,
            )
          : null;

      final shouldRunLlm = includeLlmChecks && c.runLlmStepCheck;
      if (!shouldRunLlm) {
        results.add(
          _combineCaseSides(
            testCase: c,
            hasOriginalBaseline: original != null,
            candOffline: candOffline,
            origOffline: origOffline,
            llmNote: c.expectedAction != null && !candOffline.hasAssertions
                ? 'Offline mode — action check skipped.'
                : null,
          ),
        );
        continue;
      }

      if (!_aiService.isConfigured) {
        results.add(
          _combineCaseSides(
            testCase: c,
            hasOriginalBaseline: original != null,
            candOffline: candOffline,
            origOffline: origOffline,
            llmNote: 'API key not configured — LLM check skipped.',
          ),
        );
        continue;
      }

      final candLlm = await _runLlmSingleStepCheck(
        targetType: targetType,
        evaluatedTarget: candidate,
        matchedSkill: candOffline.matchedSkill,
        matchedParams: candOffline.resolvedParams,
        testCase: c,
        cancelToken: cancelToken,
      );
      if (candLlm.cancelled || cancelToken?.isCancelled == true) {
        cancelled = true;
        break;
      }

      _LlmSideOutcome? origLlm;
      if (original != null && origOffline != null) {
        origLlm = await _runLlmSingleStepCheck(
          targetType: targetType,
          evaluatedTarget: original,
          matchedSkill: origOffline.matchedSkill,
          matchedParams: origOffline.resolvedParams,
          testCase: c,
          cancelToken: cancelToken,
        );
        if (origLlm.cancelled || cancelToken?.isCancelled == true) {
          cancelled = true;
          break;
        }
      }

      results.add(
        _combineCaseSides(
          testCase: c,
          hasOriginalBaseline: original != null,
          candOffline: candOffline,
          origOffline: origOffline,
          candLlm: candLlm,
          origLlm: origLlm,
        ),
      );
    }

    return GoldenSuiteRunResult(
      executedAt: DateTime.now(),
      includeLlmChecks: includeLlmChecks,
      cancelled: cancelled,
      hasOriginalBaseline: original != null,
      caseResults: results,
    );
  }

  GoldenCaseResult _evaluateCaseOfflineOnly({
    required GoldenTargetType targetType,
    required dynamic candidate,
    dynamic original,
    required GoldenTestCase testCase,
  }) {
    if (!testCase.isEnabled) {
      return GoldenCaseResult(
        testCase: testCase,
        hasOriginalBaseline: original != null,
        originalPassed: original != null,
        candidatePassed: true,
        offlinePassed: true,
        verdict: GoldenCaseVerdict.skipped,
        llmNote: 'Disabled',
      );
    }
    final candOffline = _evaluateOfflineSide(
      targetType: targetType,
      evaluatedTarget: candidate,
      testCase: testCase,
    );
    final origOffline = original != null
        ? _evaluateOfflineSide(
            targetType: targetType,
            evaluatedTarget: original,
            testCase: testCase,
          )
        : null;
    return _combineCaseSides(
      testCase: testCase,
      hasOriginalBaseline: original != null,
      candOffline: candOffline,
      origOffline: origOffline,
    );
  }

  _OfflineSideOutcome _evaluateOfflineSide({
    required GoldenTargetType targetType,
    required dynamic evaluatedTarget,
    required GoldenTestCase testCase,
  }) {
    final failures = <String>[];
    var hasAssertions = false;
    CustomSkill? matchedSkill;
    String? matchedCanonicalSkillId;
    var resolvedParams = <String, String>{};
    var warnings = <String>[];
    String summary = '';

    if (targetType == GoldenTargetType.skill) {
      final skill = evaluatedTarget as CustomSkill;
      final canonicalTargetId = skill.draftOfSkillId ?? skill.id;
      final pool = _skillService
          .getAllSkills(includeDisabled: false, includeDrafts: false)
          .where((s) => s.id != skill.id && s.id != canonicalTargetId)
          .toList();
      if (skill.isEnabled) {
        pool.add(skill);
      }

      final match = SkillRouterService.matchOfflineDeterministic(
        userGoal: testCase.userPrompt,
        availableSkills: pool,
        manualParameters: testCase.manualParameters,
      );
      matchedSkill = match?.skill;
      matchedCanonicalSkillId = matchedSkill == null
          ? null
          : (matchedSkill.draftOfSkillId ?? matchedSkill.id);

      if (testCase.expectNoSkill) {
        hasAssertions = true;
        if (matchedSkill != null) {
          failures.add(
            'Expected no skill match, but matched "${matchedSkill.name}" ($matchedCanonicalSkillId).',
          );
        }
      } else if (testCase.expectedSkillId != null &&
          testCase.expectedSkillId!.trim().isNotEmpty) {
        hasAssertions = true;
        final expected = testCase.expectedSkillId!.trim();
        final matchesTarget = matchedSkill != null &&
            (matchedCanonicalSkillId == expected || matchedSkill.id == expected);
        if (!matchesTarget) {
          failures.add(
            'Expected skill "$expected", got ${matchedCanonicalSkillId ?? "none"} offline.',
          );
        }
      }

      resolvedParams = _mergeSkillParameters(skill, testCase.manualParameters);
      final expansion = _skillService.resolveExpandedSteps(
        skill,
        parameters: resolvedParams,
      );
      warnings = expansion.warnings;
      if (!testCase.expectNoSkill && expansion.warnings.isNotEmpty) {
        hasAssertions = true;
        failures.add('Expansion warnings: ${expansion.warnings.join('; ')}');
      }

      _checkConfirmationAssertion(
        testCase: testCase,
        expandedSteps: expansion.steps,
        failures: failures,
        onAssertionChecked: () => hasAssertions = true,
      );

      if (testCase.manualParameters.isNotEmpty && !testCase.expectNoSkill) {
        hasAssertions = true;
        for (final p in skill.parameters) {
          if (p.isRequired &&
              (resolvedParams[p.name] == null ||
                  resolvedParams[p.name]!.trim().isEmpty)) {
            failures.add('Missing required parameter "${p.name}".');
          }
        }
      }

      if (testCase.expectedAction == null &&
          testCase.expectedParamsContains.isNotEmpty) {
        hasAssertions = true;
        _checkParamsContains(
          expected: testCase.expectedParamsContains,
          actual: resolvedParams,
          failures: failures,
        );
      }

      summary = matchedSkill != null
          ? 'Matched ${matchedSkill.name} (${expansion.steps.length} steps)'
          : 'No offline keyword match (${expansion.steps.length} steps)';
    } else {
      final persona = evaluatedTarget as AgentPersona;
      final canonicalTargetId = persona.draftOfPersonaId ?? persona.id;
      final personaPool = _personaService
          .getAllPersonas(includeDrafts: false)
          .where((p) => p.id != persona.id && p.id != canonicalTargetId)
          .toList()
        ..add(persona);
      final enabledSkills = _skillService.getAllSkills(
        includeDisabled: false,
        includeDrafts: false,
      );

      final router = PersonaRouterService(
        _aiService,
        personaService: _personaService,
        skillService: _skillService,
      );
      final decision = router.resolveOfflineHeuristic(
        testCase.userPrompt,
        personasOverride: personaPool,
        skillsOverride: enabledSkills,
        routinesOverride: const <AutonomousRoutine>[],
      );

      final scopedSkills = _skillService.getSkillsByIds(
        decision.persona.assignedSkillIds,
        includeDisabled: false,
        includeDrafts: false,
      );
      final match = SkillRouterService.matchOfflineDeterministic(
        userGoal: decision.effectiveQuery,
        availableSkills: scopedSkills,
        manualParameters: testCase.manualParameters,
      );
      matchedSkill = match?.skill;
      matchedCanonicalSkillId = matchedSkill == null
          ? null
          : (matchedSkill.draftOfSkillId ?? matchedSkill.id);

      if (testCase.expectNoSkill) {
        hasAssertions = true;
        if (matchedSkill != null) {
          failures.add(
            'Expected no skill match, but persona "${decision.persona.name}" matched "$matchedCanonicalSkillId".',
          );
        }
      } else if (testCase.expectedSkillId != null &&
          testCase.expectedSkillId!.trim().isNotEmpty) {
        hasAssertions = true;
        final expected = testCase.expectedSkillId!.trim();
        final matches = matchedSkill != null &&
            (matchedCanonicalSkillId == expected || matchedSkill.id == expected);
        if (!matches) {
          failures.add(
            'Persona "${decision.persona.name}" routed skill ${matchedCanonicalSkillId ?? "none"} instead of "$expected".',
          );
        }
      }

      if (matchedSkill != null) {
        resolvedParams =
            _mergeSkillParameters(matchedSkill, testCase.manualParameters);
        final expansion = _skillService.resolveExpandedSteps(
          matchedSkill,
          parameters: resolvedParams,
        );
        warnings = expansion.warnings;
        if (!testCase.expectNoSkill && expansion.warnings.isNotEmpty) {
          hasAssertions = true;
          failures.add('Expansion warnings: ${expansion.warnings.join('; ')}');
        }
        _checkConfirmationAssertion(
          testCase: testCase,
          expandedSteps: expansion.steps,
          failures: failures,
          onAssertionChecked: () => hasAssertions = true,
        );
        if (testCase.expectedAction == null &&
            testCase.expectedParamsContains.isNotEmpty) {
          hasAssertions = true;
          _checkParamsContains(
            expected: testCase.expectedParamsContains,
            actual: resolvedParams,
            failures: failures,
          );
        }
      } else if (testCase.expectedRequiresConfirmation != null) {
        hasAssertions = true;
        failures.add(
          'Expected confirmation gate check, but no skill matched offline.',
        );
      } else if (testCase.expectedAction == null &&
          testCase.expectedParamsContains.isNotEmpty) {
        hasAssertions = true;
        failures.add('Expected parameters could not be verified without a skill match.');
      }

      summary =
          'Persona ${decision.persona.name} -> ${matchedCanonicalSkillId ?? "direct chat"}';
    }

    return _OfflineSideOutcome(
      passed: failures.isEmpty,
      hasAssertions: hasAssertions,
      failures: failures,
      warnings: warnings,
      matchedSkill: matchedSkill,
      matchedCanonicalSkillId: matchedCanonicalSkillId,
      resolvedParams: resolvedParams,
      summary: summary,
    );
  }

  static Map<String, String> _mergeSkillParameters(
    CustomSkill skill,
    Map<String, String> manualParameters,
  ) {
    final merged = <String, String>{};
    for (final p in skill.parameters) {
      if (p.defaultValue != null && p.defaultValue!.isNotEmpty) {
        merged[p.name] = p.defaultValue!;
      }
    }
    manualParameters.forEach((k, v) {
      if (v.isNotEmpty) merged[k] = v;
    });
    return merged;
  }

  static void _checkConfirmationAssertion({
    required GoldenTestCase testCase,
    required List<ResolvedRecipeStep> expandedSteps,
    required List<String> failures,
    required void Function() onAssertionChecked,
  }) {
    final expectedConfirm = testCase.expectedRequiresConfirmation;
    if (expectedConfirm == null) return;
    onAssertionChecked();

    if (testCase.recipeStepIndex != null) {
      final idx = testCase.recipeStepIndex!;
      if (idx < 0 || idx >= expandedSteps.length) {
        failures.add(
          'Recipe step index $idx out of bounds (${expandedSteps.length} steps).',
        );
        return;
      }
      final actual = expandedSteps[idx].step.requiresConfirmation;
      if (actual != expectedConfirm) {
        failures.add(
          'Step ${idx + 1} confirmation=$actual (expected $expectedConfirm).',
        );
      }
      return;
    }

    final anyConfirm = expandedSteps.any((s) => s.step.requiresConfirmation);
    if (anyConfirm != expectedConfirm) {
      failures.add(
        'Skill confirmation=$anyConfirm (expected $expectedConfirm).',
      );
    }
  }

  static void _checkParamsContains({
    required Map<String, String> expected,
    required Map<String, dynamic> actual,
    required List<String> failures,
  }) {
    expected.forEach((k, expectedVal) {
      final actualVal = actual[k]?.toString() ?? '';
      if (!actualVal.toLowerCase().contains(expectedVal.toLowerCase())) {
        failures.add(
          'Param "$k"="${actualVal}" did not contain "$expectedVal".',
        );
      }
    });
  }

  Future<_LlmSideOutcome> _runLlmSingleStepCheck({
    required GoldenTargetType targetType,
    required dynamic evaluatedTarget,
    required CustomSkill? matchedSkill,
    required Map<String, String> matchedParams,
    required GoldenTestCase testCase,
    CancellationToken? cancelToken,
  }) async {
    final AgentPersona? persona = targetType == GoldenTargetType.persona
        ? (evaluatedTarget as AgentPersona)
        : null;
    final CustomSkill? activeRecipe = targetType == GoldenTargetType.skill
        ? (testCase.expectNoSkill ? null : evaluatedTarget as CustomSkill)
        : matchedSkill;

    final screenText = ScreenFormatter.formatNodes(
      nodes: testCase.mockScreenNodes,
      packageName: testCase.mockScreenPackage.isNotEmpty
          ? testCase.mockScreenPackage
          : null,
      task: testCase.userPrompt,
      compressed: _aiService.useScreenCompression,
    );

    String triggerBlock = '';
    if (testCase.mockTriggerPayload != null &&
        testCase.mockTriggerPayload!.isNotEmpty) {
      final evt = TriggerEvent(
        triggerType: testCase.mockTriggerPayload!['trigger_type']?.toString() ??
            'golden_fixture',
        payload: testCase.mockTriggerPayload!,
      );
      triggerBlock = '\n${TriggerRegistry().buildPromptContextBlock(evt)}\n';
    }

    String recipeDirective = '';
    if (activeRecipe != null) {
      final expansion = _skillService.resolveExpandedSteps(
        activeRecipe,
        parameters: matchedParams,
      );
      if (expansion.steps.isNotEmpty) {
        final idx = (testCase.recipeStepIndex ?? 0)
            .clamp(0, expansion.steps.length - 1);
        recipeDirective = TaskPromptBuilder.buildRecipeDirective(
          activeRecipe: activeRecipe,
          expandedRecipeSteps: expansion.steps,
          recipeStepIndex: idx,
        );
      }
    }

    String memoryBlock = '';
    if (persona != null) {
      final lookupPersona =
          persona.isDraft && persona.draftOfPersonaId != null
              ? persona.copyWith(id: persona.draftOfPersonaId)
              : persona;
      final mem = await _memoryService.buildPromptContext(
        lookupPersona,
        queryText: testCase.userPrompt,
        screenContent: screenText,
      );
      if (mem.isNotEmpty) memoryBlock = '\n$mem\n';
    }

    final historyLines = <String>[];
    if (testCase.priorActionHistory != null) {
      for (final h in testCase.priorActionHistory!) {
        final sNum = h['step']?.toString() ?? '?';
        final hAct = h['action']?.toString() ?? '';
        final hStatus = h['status']?.toString() ?? '';
        if (hAct.isNotEmpty) {
          historyLines.add('Step $sNum: $hAct -> $hStatus');
        }
      }
    }

    final personaModifier = persona != null
        ? TaskPromptBuilder.formatPersonaModifier(persona)
        : '';
    final systemPrompt = TaskPromptBuilder.buildTaskSystemPrompt(
      toolRegistry: AgentToolRegistry(
        screenAutomation: ScreenAutomationService(),
        appLauncher: AppLauncherService(),
        shizuku: ShizukuService(),
        mcpServers: McpServerService(),
      ),
      origin: TaskOriginContext.homeChat(),
      persona: persona,
      includeNotifyUser: true,
      includeAskHuman: true,
    );
    final userPrompt = TaskPromptBuilder.buildStepUserPrompt(
      userGoal: testCase.userPrompt,
      screenContent: screenText,
      stepNumber: (testCase.recipeStepIndex ?? 0) + 1,
      maxSteps: 15,
      personaModifier: personaModifier,
      triggerContextBlock: triggerBlock,
      memoryBlock: memoryBlock,
      recipeDirective: recipeDirective,
      executedActionHistory: historyLines,
      previousActionResult: testCase.previousActionResult,
    );

    if (cancelToken?.isCancelled == true) {
      return const _LlmSideOutcome(passed: false, cancelled: true);
    }

    try {
      final aiFuture = AiService.runWithCancellationCheck(
        () => cancelToken?.isCancelled ?? false,
        () => _aiService.sendTaskMessage(
          systemPrompt,
          userPrompt,
          temperatureOverride: persona?.temperatureOverride,
        ),
      );
      final AiResponse? response = cancelToken != null
          ? await Future.any<AiResponse?>([
              aiFuture.then<AiResponse?>((r) => r),
              cancelToken.cancelledFuture.then<AiResponse?>((_) => null),
            ])
          : await aiFuture;

      if (response == null || cancelToken?.isCancelled == true) {
        return const _LlmSideOutcome(passed: false, cancelled: true);
      }

      final jsonStr = AiService.extractJsonObject(response.content);
      final parsed = jsonDecode(jsonStr) as Map<String, dynamic>;
      final actualAction = parsed['action']?.toString().trim() ?? '';
      final actualParams = parsed['params'] is Map
          ? Map<String, dynamic>.from(parsed['params'] as Map)
          : const <String, dynamic>{};

      final failures = <String>[];
      if (testCase.expectedAction != null &&
          testCase.expectedAction!.trim().isNotEmpty &&
          actualAction != testCase.expectedAction!.trim()) {
        failures.add(
          'Expected action "${testCase.expectedAction}", got "$actualAction".',
        );
      }
      if (testCase.expectedParamsContains.isNotEmpty) {
        _checkParamsContains(
          expected: testCase.expectedParamsContains,
          actual: actualParams,
          failures: failures,
        );
      }

      return _LlmSideOutcome(
        passed: failures.isEmpty,
        failures: failures,
        action: actualAction,
        params: actualParams,
      );
    } catch (e) {
      if (cancelToken?.isCancelled == true) {
        return const _LlmSideOutcome(passed: false, cancelled: true);
      }
      return _LlmSideOutcome(
        passed: false,
        failures: ['LLM step check error: $e'],
      );
    }
  }

  GoldenCaseResult _combineCaseSides({
    required GoldenTestCase testCase,
    required bool hasOriginalBaseline,
    required _OfflineSideOutcome candOffline,
    _OfflineSideOutcome? origOffline,
    _LlmSideOutcome? candLlm,
    _LlmSideOutcome? origLlm,
    String? llmNote,
  }) {
    final llmRan = candLlm != null && !candLlm.cancelled;
    final pureLlmWithoutRun =
        !llmRan && !candOffline.hasAssertions && testCase.expectedAction != null;

    if (pureLlmWithoutRun) {
      return GoldenCaseResult(
        testCase: testCase,
        hasOriginalBaseline: hasOriginalBaseline,
        originalPassed: hasOriginalBaseline,
        candidatePassed: true,
        offlinePassed: candOffline.passed,
        llmRan: false,
        verdict: GoldenCaseVerdict.skipped,
        candidateMatchedSkillId: candOffline.matchedCanonicalSkillId,
        candidateWarnings: candOffline.warnings,
        originalSummary: origOffline?.summary,
        candidateSummary: candOffline.summary,
        llmNote: llmNote ?? 'Requires LLM pass to verify action assertion.',
      );
    }

    final candFailures = <String>[
      ...candOffline.failures,
      if (candLlm != null) ...candLlm.failures,
    ];
    final origFailures = <String>[
      if (origOffline != null) ...origOffline.failures,
      if (origLlm != null) ...origLlm.failures,
    ];

    final candPassed = candFailures.isEmpty;
    final origPassed = hasOriginalBaseline ? origFailures.isEmpty : true;

    final GoldenCaseVerdict verdict;
    if (!hasOriginalBaseline) {
      verdict =
          candPassed ? GoldenCaseVerdict.passed : GoldenCaseVerdict.failed;
    } else if (origPassed && candPassed) {
      verdict = GoldenCaseVerdict.passed;
    } else if (origPassed && !candPassed) {
      verdict = GoldenCaseVerdict.regressed;
    } else if (!origPassed && candPassed) {
      verdict = GoldenCaseVerdict.improved;
    } else {
      verdict = GoldenCaseVerdict.failed;
    }

    return GoldenCaseResult(
      testCase: testCase,
      hasOriginalBaseline: hasOriginalBaseline,
      originalPassed: origPassed,
      candidatePassed: candPassed,
      offlinePassed: candOffline.passed,
      llmRan: llmRan,
      llmPassed: llmRan ? candLlm.passed : null,
      verdict: verdict,
      offlineFailures: candFailures,
      originalFailures: origFailures,
      originalSummary: origOffline?.summary,
      candidateSummary: candOffline.summary,
      candidateMatchedSkillId: candOffline.matchedCanonicalSkillId,
      candidateAction: candLlm?.action,
      candidateParams: candLlm?.params,
      candidateWarnings: candOffline.warnings,
      llmNote: llmNote,
    );
  }
}

class _OfflineSideOutcome {
  final bool passed;
  final bool hasAssertions;
  final List<String> failures;
  final List<String> warnings;
  final CustomSkill? matchedSkill;
  final String? matchedCanonicalSkillId;
  final Map<String, String> resolvedParams;
  final String summary;

  const _OfflineSideOutcome({
    required this.passed,
    required this.hasAssertions,
    required this.failures,
    required this.warnings,
    required this.matchedSkill,
    required this.matchedCanonicalSkillId,
    required this.resolvedParams,
    required this.summary,
  });
}

class _LlmSideOutcome {
  final bool passed;
  final bool cancelled;
  final List<String> failures;
  final String? action;
  final Map<String, dynamic>? params;

  const _LlmSideOutcome({
    required this.passed,
    this.cancelled = false,
    this.failures = const [],
    this.action,
    this.params,
  });
}
