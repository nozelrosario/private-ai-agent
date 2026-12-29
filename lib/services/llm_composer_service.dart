import 'dart:convert';
import 'dart:developer' as developer;
import 'package:flutter/foundation.dart';
import '../models/agent_persona.dart';
import '../models/agent_tool.dart';
import '../models/custom_skill.dart';
import '../models/mcp_server.dart';
import '../utils/json_helpers.dart';
import 'ai_service.dart';
import 'custom_skill_service.dart';
import 'mcp_server_service.dart';
import 'persona_service.dart';
import 'prompt_context_optimizer.dart';
import 'task_history_logger.dart';

class DuplicateWarning {
  final String entityType; // 'skill' | 'persona'
  final String existingId;
  final String existingName;
  final String reason;
  final String suggestedAction; // 'reuse' | 'enhance'

  const DuplicateWarning({
    required this.entityType,
    required this.existingId,
    required this.existingName,
    required this.reason,
    this.suggestedAction = 'reuse',
  });

  factory DuplicateWarning.fromJson(
    Map<String, dynamic> json, {
    required String defaultEntityType,
  }) {
    return DuplicateWarning(
      entityType:
          JsonHelpers.asOptionalText(json['entity_type']) ?? defaultEntityType,
      existingId: JsonHelpers.asOptionalText(json['existing_id']) ?? '',
      existingName:
          JsonHelpers.asOptionalText(json['existing_name']) ?? 'Existing Item',
      reason: JsonHelpers.asTextBlock(json['reason']) ??
          'Similar capability already exists.',
      suggestedAction:
          JsonHelpers.asOptionalText(json['suggested_action']) ?? 'reuse',
    );
  }
}

class SkillCompositionResult {
  final CustomSkill skill;
  final String rationale;
  final List<DuplicateWarning> duplicateWarnings;
  final List<String> suggestedTestPrompts;

  const SkillCompositionResult({
    required this.skill,
    required this.rationale,
    this.duplicateWarnings = const [],
    this.suggestedTestPrompts = const [],
  });
}

class PersonaCompositionResult {
  final AgentPersona persona;
  final List<CustomSkill> proposedNewSkills;
  final String rationale;
  final List<DuplicateWarning> duplicateWarnings;
  final List<String> suggestedTestPrompts;

  const PersonaCompositionResult({
    required this.persona,
    this.proposedNewSkills = const [],
    required this.rationale,
    this.duplicateWarnings = const [],
    this.suggestedTestPrompts = const [],
  });
}

class ComposerTurn {
  final String role; // 'user' | 'assistant'
  final String summary;

  const ComposerTurn({required this.role, required this.summary});
}

class LlmComposerService {
  final AiService _aiService;
  final CustomSkillService _skillService;
  final PersonaService _personaService;

  LlmComposerService(
    this._aiService, {
    CustomSkillService? skillService,
    PersonaService? personaService,
  })  : _skillService = skillService ?? CustomSkillService(),
        _personaService = personaService ?? PersonaService();

  static const Set<String> _validSkillIcons = {
    'star',
    'chat',
    'play_circle_filled',
    'wifi',
    'alarm',
    'shopping_cart',
    'email',
    'navigation',
    'settings',
    'photo_camera',
    'account_balance',
    'work',
    'folder',
    'mic',
    'flashlight_on',
    'location_on',
    'notifications',
    'memory',
    'content_paste',
  };

  static const Set<String> _validPersonaIcons = {
    'smart_toy',
    'chat',
    'settings_suggest',
    'play_circle_filled',
    'account_balance',
    'shopping_cart',
    'work',
    'star',
  };

  static const int _composerInitialMaxTokens = 4096;
  static const int _composerEscalateMaxTokens = 8192;
  static const int _composerStage1MaxTokens = 384;
  static const Duration _composerIdleTimeout = Duration(seconds: 60);

  Future<Map<String, dynamic>> _requestComposerJson({
    required String systemPrompt,
    required String prompt,
    required String operation,
    String catalogMode = 'direct',
    double temperature = 0.3,
    bool Function()? isCancelled,
  }) async {
    final sw = Stopwatch()..start();
    try {
      return await _aiService.sendStructuredJsonRequest(
        systemPrompt: systemPrompt,
        prompt: prompt,
        minMaxTokens: _composerInitialMaxTokens,
        escalateMaxTokensOnLength: _composerEscalateMaxTokens,
        temperatureOverride: temperature,
        parseRetries: 1,
        maxRetries: 1,
        stream: true,
        idleTimeout: _composerIdleTimeout,
        isCancelled: isCancelled,
      );
    } finally {
      sw.stop();
      developer.log(
        'Composer Done [op=$operation, mode=$catalogMode, '
        'sysChars=${systemPrompt.length}, userChars=${prompt.length}, '
        'elapsedMs=${sw.elapsedMilliseconds}]',
        name: 'LlmComposer',
      );
    }
  }

  static String _truncateText(String text, int maxChars) {
    final trimmed = text.trim();
    if (trimmed.length <= maxChars) return trimmed;
    return '${trimmed.substring(0, maxChars)}...';
  }

  List<ResolvedMcpToolTarget> _eligibleComposerMcpTools({
    AgentPersona? targetPersona,
  }) {
    final mcpService = McpServerService();
    if (!mcpService.mcpEnabled) return const [];
    final origin = TaskOriginContext.homeChat();
    if (targetPersona != null) {
      return mcpService.eligibleTools(persona: targetPersona, origin: origin);
    }
    // For global skill/persona creation, respect exposeGlobally (do not leak private servers).
    return mcpService.eligibleTools(persona: null, origin: origin);
  }

  Future<
      ({
        Map<String, dynamic> catalog,
        Set<String>? actionCategories,
        List<String> hydratedMcpNames,
        String mode,
      })> _buildAdaptiveCatalogContext({
    required String query,
    required bool isRefine,
    bool isPersonaComposition = false,
    AgentPersona? targetPersona,
    Set<String> forceSkillIds = const <String>{},
    Set<String> forcePersonaIds = const <String>{},
    Set<String> forceMcpServerSlugs = const <String>{},
    Set<String> forceMcpToolNames = const <String>{},
    bool Function()? isCancelled,
  }) async {
    final skills = _skillService.getAllSkills(includeDisabled: true);
    final personas = _personaService.getAllPersonas();
    final mcpService = McpServerService();
    final allMcpTools = _eligibleComposerMcpTools(targetPersona: targetPersona);
    final effectiveMcpCap = mcpService.promptToolCap <
            PromptContextOptimizer.composerTopMcpTools
        ? mcpService.promptToolCap
        : PromptContextOptimizer.composerTopMcpTools;

    final estimatedChars = skills.length * 220 +
        personas.length * 160 +
        allMcpTools.length * 70;
    final useTwoStage = !isRefine &&
        PromptContextOptimizer.shouldUseTwoStageCatalog(
          skillCount: skills.length,
          mcpToolCount: allMcpTools.length,
          estimatedCatalogChars: estimatedChars,
        );

    Set<String> selectedSkillIds = {...forceSkillIds};
    Set<String> selectedPersonaIds = {...forcePersonaIds};
    Set<String> selectedMcpSlugs = {...forceMcpServerSlugs};
    Set<String>? selectedActionCategories;
    var stage1Succeeded = false;
    var mode = isRefine ? 'refine_focused' : 'tier0_compact';

    if (useTwoStage) {
      final picked = await _selectRelevantCatalogWithLlm(
        query: query,
        skills: skills,
        personas: personas,
        allMcpTools: allMcpTools,
        includePersonas: isPersonaComposition,
        isCancelled: isCancelled,
      );
      if (picked != null) {
        stage1Succeeded = true;
        selectedSkillIds.addAll(picked.skillIds);
        selectedPersonaIds.addAll(picked.personaIds);
        selectedMcpSlugs.addAll(picked.mcpServerSlugs);
        if (picked.actionCategories.isNotEmpty) {
          selectedActionCategories = picked.actionCategories;
        }
        mode = 'two_stage';
      }
    }

    final skillPool = (stage1Succeeded && selectedSkillIds.isNotEmpty)
        ? skills.where((s) => selectedSkillIds.contains(s.id)).toList()
        : skills;
    final skillSlice = PromptContextOptimizer.selectRelevantSkills(
      query,
      skillPool,
      maxFull: PromptContextOptimizer.composerTopSkills,
      forceIncludeIds: selectedSkillIds,
    );
    final personaSlice = isPersonaComposition
        ? PromptContextOptimizer.selectRelevantPersonas(
            query,
            (stage1Succeeded && selectedPersonaIds.isNotEmpty)
                ? personas
                    .where((p) => selectedPersonaIds.contains(p.id))
                    .toList()
                : personas,
            maxFull: PromptContextOptimizer.composerTopPersonas,
            forceIncludeIds: selectedPersonaIds,
          )
        : const ScoredCatalogSlice<AgentPersona>(top: [], rest: []);

    final mcpCandidatePool = stage1Succeeded
        ? allMcpTools
            .where(
              (t) =>
                  selectedMcpSlugs.contains(t.server.slug) ||
                  forceMcpToolNames.contains(t.exposedName) ||
                  forceMcpToolNames.contains(t.tool.name),
            )
            .toList()
        : allMcpTools;
    final hydratedMcpTools = mcpCandidatePool.isEmpty
        ? const <ResolvedMcpToolTarget>[]
        : PromptContextOptimizer.selectRelevantMcpTools(
            query,
            mcpCandidatePool,
            maxTools: effectiveMcpCap,
            forceIncludeSlugs: selectedMcpSlugs,
            forceIncludeNames: forceMcpToolNames,
          );

    // Group hydrated MCP tools compactly by server slug.
    final mcpBySlug = <String, Map<String, dynamic>>{};
    final hydratedMcpNames = <String>[];
    for (final target in hydratedMcpTools) {
      hydratedMcpNames.add(target.exposedName);
      final bucket = mcpBySlug.putIfAbsent(
        target.server.slug,
        () => {
          'id': target.server.id,
          'slug': target.server.slug,
          'name': target.server.name,
          'tools': <String>[],
        },
      );
      (bucket['tools'] as List<String>).add(target.exposedName);
    }

    // For refine calls, omit unrelated rest items completely to stay lean.
    final compactOtherSkills = isRefine
        ? const <String>[]
        : (stage1Succeeded ? const <CustomSkill>[] : skillSlice.rest)
            .take(25)
            .map((s) => '${s.id}: ${s.name}')
            .toList();
    final compactOtherPersonas = (isRefine || !isPersonaComposition)
        ? const <String>[]
        : (stage1Succeeded ? const <AgentPersona>[] : personaSlice.rest)
            .take(15)
            .map((p) => '${p.id}: ${p.name}')
            .toList();

    selectedActionCategories ??= _inferComposerActionCategories(
      query,
      includeAllIfEmpty: !useTwoStage && allMcpTools.length <= 8,
    );

    final catalog = <String, dynamic>{
      'existing_skills': skillSlice.top
          .map((s) => {
                'id': s.id,
                'name': s.name,
                'category': s.category,
                'description': _truncateText(s.description, 140),
                'trigger_keywords': s.triggerKeywords.take(5).toList(),
                if (s.parameters.isNotEmpty)
                  'parameters': s.parameters
                      .map((p) => {
                            'name': p.name,
                            'type': p.type,
                            'is_required': p.isRequired,
                            if (p.description.trim().isNotEmpty)
                              'description': _truncateText(p.description, 80),
                          })
                      .toList(),
              })
          .toList(),
      if (compactOtherSkills.isNotEmpty)
        'other_skills_index': compactOtherSkills,
      if (isPersonaComposition || personaSlice.top.isNotEmpty)
        'existing_personas': personaSlice.top
            .map((p) => {
                  'id': p.id,
                  'name': p.name,
                  'description': _truncateText(p.description, 120),
                  'assigned_skill_ids': p.assignedSkillIds,
                  'mcp_scope_mode': p.mcpScopeMode.storageValue,
                  if (p.allowedMcpServerIds != null)
                    'allowed_mcp_server_ids': p.allowedMcpServerIds,
                })
            .toList(),
      if (compactOtherPersonas.isNotEmpty)
        'other_personas_index': compactOtherPersonas,
      if (mcpBySlug.isNotEmpty)
        'available_mcp_servers': mcpBySlug.values.toList(),
    };

    return (
      catalog: catalog,
      actionCategories: selectedActionCategories,
      hydratedMcpNames: hydratedMcpNames,
      mode: mode,
    );
  }

  Set<String>? _inferComposerActionCategories(
    String query, {
    required bool includeAllIfEmpty,
  }) {
    final inferred = PromptContextOptimizer.inferToolCategories(query);
    if (inferred.isEmpty) {
      return includeAllIfEmpty ? null : const <String>{};
    }
    return inferred;
  }

  Future<
      ({
        Set<String> skillIds,
        Set<String> personaIds,
        Set<String> mcpServerSlugs,
        Set<String> actionCategories,
      })?> _selectRelevantCatalogWithLlm({
    required String query,
    required List<CustomSkill> skills,
    required List<AgentPersona> personas,
    required List<ResolvedMcpToolTarget> allMcpTools,
    required bool includePersonas,
    bool Function()? isCancelled,
  }) async {
    final skillIndex = skills
        .take(60)
        .map(PromptContextOptimizer.skillFingerprint)
        .toList();
    final personaIndex = includePersonas
        ? personas.take(30).map(PromptContextOptimizer.personaFingerprint).toList()
        : const <String>[];

    final mcpBySlug = <String, ({McpServerConfig server, List<McpToolDescriptor> tools})>{};
    for (final t in allMcpTools) {
      mcpBySlug
          .putIfAbsent(
            t.server.slug,
            () => (server: t.server, tools: <McpToolDescriptor>[]),
          )
          .tools
          .add(t.tool);
    }
    final mcpIndex = mcpBySlug.values
        .map((b) => PromptContextOptimizer.mcpServerFingerprint(b.server, b.tools))
        .toList();

    const selectorSystem = '''
Select ONLY the existing items relevant for duplicate checks, sub-skill reuse, and tool selection.
Categories: files_media, camera_hardware, device_telemetry, personal_os
JSON ONLY:
{
  "skill_ids": [],
  "persona_ids": [],
  "mcp_servers": [],
  "action_categories": []
}
''';

    final promptBuf = StringBuffer()
      ..writeln('REQUEST: "$query"')
      ..writeln('SKILLS INDEX:')
      ..writeln(skillIndex.map((s) => '- $s').join('\n'));
    if (personaIndex.isNotEmpty) {
      promptBuf
        ..writeln('PERSONAS INDEX:')
        ..writeln(personaIndex.map((p) => '- $p').join('\n'));
    }
    if (mcpIndex.isNotEmpty) {
      promptBuf
        ..writeln('MCP SERVERS INDEX:')
        ..writeln(mcpIndex.map((m) => '- $m').join('\n'));
    }

    try {
      final decoded = await _aiService.sendStructuredJsonRequest(
        systemPrompt: selectorSystem,
        prompt: promptBuf.toString(),
        minMaxTokens: _composerStage1MaxTokens,
        temperatureOverride: 0.1,
        parseRetries: 0,
        maxRetries: 1,
        stream: true,
        idleTimeout: const Duration(seconds: 30),
        isCancelled: isCancelled,
      );
      final knownSkillIds = skills.map((s) => s.id).toSet();
      final knownPersonaIds = personas.map((p) => p.id).toSet();
      final knownSlugs = mcpBySlug.keys.toSet();
      return (
        skillIds: JsonHelpers.asStringList(decoded['skill_ids'])
            .where(knownSkillIds.contains)
            .toSet(),
        personaIds: JsonHelpers.asStringList(decoded['persona_ids'])
            .where(knownPersonaIds.contains)
            .toSet(),
        mcpServerSlugs: JsonHelpers.asStringList(decoded['mcp_servers'])
            .map((s) => s.trim().toLowerCase())
            .where(knownSlugs.contains)
            .toSet(),
        actionCategories: JsonHelpers.asStringList(decoded['action_categories'])
            .map(PromptContextOptimizer.normalizeCategoryKey)
            .whereType<String>()
            .toSet(),
      );
    } catch (e) {
      if (isCancelled?.call() == true) rethrow;
      developer.log(
        'Composer Stage-1 selector fallback: $e',
        name: 'LlmComposer',
      );
      return null;
    }
  }

  /// Generates a brand-new CustomSkill draft from natural language, aware of
  /// existing skills/personas to warn on duplicates and reuse sub-skills.
  Future<SkillCompositionResult> generateSkillFromDescription(
    String description, {
    bool Function()? isCancelled,
  }) async {
    final ctx = await _buildAdaptiveCatalogContext(
      query: description,
      isRefine: false,
      isCancelled: isCancelled,
    );
    final prompt = '''
USER REQUEST TO CREATE SKILL:
"$description"

EXISTING CATALOG:
${jsonEncode(ctx.catalog)}

Design a complete CustomSkill JSON payload. Check existing_skills (and other_skills_index if present) carefully:
- If an existing skill already satisfies or closely overlaps this request, list it in "duplicate_warnings" with suggested_action ("reuse" or "enhance").
- If part of the workflow matches an existing skill, reuse it via a step with "action_type_hint": "use_skill", "referenced_skill_id": "<existing_id>", and optional "parameter_mappings".
''';

    final decoded = await _requestComposerJson(
      systemPrompt: _buildSkillComposerSystemPrompt(
        actionCategories: ctx.actionCategories,
        mcpActions: ctx.hydratedMcpNames,
      ),
      prompt: prompt,
      operation: 'generate_skill',
      catalogMode: ctx.mode,
      temperature: 0.35,
      isCancelled: isCancelled,
    );

    return parseSkillCompositionResponse(decoded);
  }

  /// Iteratively refines an existing generated or enhanced Skill draft.
  Future<SkillCompositionResult> refineSkillComposition({
    required CustomSkill currentDraft,
    required String refinementInstruction,
    List<ComposerTurn> history = const [],
    bool Function()? isCancelled,
  }) async {
    final draftActionHints = currentDraft.steps
        .map((s) => s.actionTypeHint ?? SkillActionTypes.custom)
        .toList();
    final refSkillIds = currentDraft.referencedSkillIds.toSet();
    final refMcpNames = draftActionHints
        .where((h) => h.startsWith('mcp__'))
        .toSet();
    final query =
        '${currentDraft.name} ${currentDraft.description} $refinementInstruction';
    final ctx = await _buildAdaptiveCatalogContext(
      query: query,
      isRefine: true,
      forceSkillIds: refSkillIds,
      forceMcpToolNames: refMcpNames,
      isCancelled: isCancelled,
    );
    final draftCategories = {
      ...?ctx.actionCategories,
      ...PromptContextOptimizer.categoriesForActionHints(draftActionHints),
    };
    final historyText = history
        .map((t) => '${t.role.toUpperCase()}: ${t.summary}')
        .join('\n');

    final prompt = '''
CURRENT SKILL DRAFT JSON:
${jsonEncode(currentDraft.toJson(includeSnapshot: false))}

CONVERSATION HISTORY:
$historyText

USER REFINEMENT INSTRUCTION:
"$refinementInstruction"

RELEVANT CATALOG:
${jsonEncode(ctx.catalog)}

Apply the requested refinement while preserving valid structure, parameters, canonical action_type_hint values, and sub-skill references.
''';

    final decoded = await _requestComposerJson(
      systemPrompt: _buildSkillComposerSystemPrompt(
        actionCategories:
            draftCategories.isEmpty ? ctx.actionCategories : draftCategories,
        mcpActions: ctx.hydratedMcpNames,
      ),
      prompt: prompt,
      operation: 'refine_skill',
      catalogMode: ctx.mode,
      isCancelled: isCancelled,
    );

    return parseSkillCompositionResponse(
      decoded,
      preserveId: currentDraft.id,
      draftOfSkillId: currentDraft.draftOfSkillId,
    );
  }

  /// Enhances an existing Skill into an isolated draft copy using optional
  /// instructions or one-tap Auto-Audit (+ optional failed TaskHistoryLogger traces).
  Future<SkillCompositionResult> enhanceSkill(
    CustomSkill existingSkill, {
    String? instruction,
    bool includeRecentFailures = true,
    List<Map<String, dynamic>>? historyOverride,
    bool Function()? isCancelled,
  }) async {
    final existingHints = existingSkill.steps
        .map((s) => s.actionTypeHint ?? SkillActionTypes.custom)
        .toList();
    final refMcpNames = existingHints
        .where((h) => h.startsWith('mcp__'))
        .toSet();
    final query =
        '${existingSkill.name} ${existingSkill.description} ${instruction ?? ''}';
    final ctx = await _buildAdaptiveCatalogContext(
      query: query,
      isRefine: false,
      forceSkillIds: {existingSkill.id, ...existingSkill.referencedSkillIds},
      forceMcpToolNames: refMcpNames,
      isCancelled: isCancelled,
    );
    final mergedCategories = {
      ...?ctx.actionCategories,
      ...PromptContextOptimizer.categoriesForActionHints(existingHints),
    };
    final failureContext = includeRecentFailures
        ? await _loadRelevantFailureTraces(
            matchIds: [existingSkill.id],
            matchNames: [existingSkill.name],
            historyOverride: historyOverride,
          )
        : const <Map<String, dynamic>>[];

    final isAutoAudit = instruction == null || instruction.trim().isEmpty;
    final existingHasConfirmation =
        existingSkill.steps.any((s) => s.requiresConfirmation);
    final userRequestedConfirmation = instruction != null &&
        RegExp(
          r'\b(confirm|confirmation|approve|approval|checkpoint|ask before)\b',
          caseSensitive: false,
        ).hasMatch(instruction);
    final confirmationRule = (!existingHasConfirmation && !userRequestedConfirmation)
        ? '\nCONFIRMATION RULE: The existing skill has "requires_confirmation": false on all steps and the user did NOT ask for confirmation checkpoints. Keep "requires_confirmation": false on every step.'
        : '';

    final goalText = isAutoAudit
        ? 'AUTO-AUDIT MODE: Analyze this skill for brittle steps, hardcoded values that should be parameters, weak trigger_keywords, or reusable existing sub-skills. Improve reliability and clarity.$confirmationRule'
        : 'USER ENHANCEMENT GOAL: "${instruction.trim()}"$confirmationRule';

    final prompt = '''
EXISTING SKILL TO ENHANCE:
${jsonEncode(existingSkill.toJson(includeSnapshot: false))}

$goalText

RECENT RELEVANT FAILURES / TRACES (if any):
${jsonEncode(failureContext)}

EXISTING CATALOG:
${jsonEncode(ctx.catalog)}

Return an improved version of this skill in the standard JSON response format, with a clear "rationale" explaining every improvement.
''';

    final decoded = await _requestComposerJson(
      systemPrompt: _buildSkillComposerSystemPrompt(
        actionCategories:
            mergedCategories.isEmpty ? ctx.actionCategories : mergedCategories,
        mcpActions: ctx.hydratedMcpNames,
      ),
      prompt: prompt,
      operation: 'enhance_skill',
      catalogMode: ctx.mode,
      isCancelled: isCancelled,
    );

    final draftId =
        'draft_${existingSkill.id}_${DateTime.now().millisecondsSinceEpoch}';
    return parseSkillCompositionResponse(
      decoded,
      preserveId: draftId,
      draftOfSkillId: existingSkill.id,
      fallbackIcon: existingSkill.icon,
      fallbackCategory: existingSkill.category,
      isEnabled: existingSkill.isEnabled,
    );
  }

  /// Generates a new AgentPersona from natural language, reusing existing
  /// assignedSkillIds and optionally proposing missing CustomSkill definitions.
  Future<PersonaCompositionResult> generatePersonaFromDescription(
    String description, {
    bool Function()? isCancelled,
  }) async {
    final ctx = await _buildAdaptiveCatalogContext(
      query: description,
      isRefine: false,
      isPersonaComposition: true,
      isCancelled: isCancelled,
    );
    final prompt = '''
USER REQUEST TO CREATE PERSONA:
"$description"

EXISTING CATALOG:
${jsonEncode(ctx.catalog)}

Design an AgentPersona JSON payload.
- Reuse matching skill IDs from existing_skills (or other_skills_index if present) in "assigned_skill_ids".
- Check existing_personas for close overlaps and report any in "duplicate_warnings".
- Only include "proposed_new_skills" if the persona clearly requires capabilities absent from existing_skills.
''';

    final decoded = await _requestComposerJson(
      systemPrompt: _personaComposerSystemPrompt,
      prompt: prompt,
      operation: 'generate_persona',
      catalogMode: ctx.mode,
      temperature: 0.35,
      isCancelled: isCancelled,
    );

    return parsePersonaCompositionResponse(decoded);
  }

  /// Iteratively refines an existing generated or enhanced Persona draft.
  Future<PersonaCompositionResult> refinePersonaComposition({
    required AgentPersona currentDraft,
    required String refinementInstruction,
    List<CustomSkill> currentProposedSkills = const [],
    List<ComposerTurn> history = const [],
    bool Function()? isCancelled,
  }) async {
    final query =
        '${currentDraft.name} ${currentDraft.description} $refinementInstruction';
    final allowedSlugs = <String>{
      for (final id in (currentDraft.allowedMcpServerIds ?? const <String>[]))
        if (McpServerService().getById(id) != null)
          McpServerService().getById(id)!.slug,
    };
    final ctx = await _buildAdaptiveCatalogContext(
      query: query,
      isRefine: true,
      isPersonaComposition: true,
      targetPersona: currentDraft,
      forceSkillIds: currentDraft.assignedSkillIds.toSet(),
      forceMcpServerSlugs: allowedSlugs,
      isCancelled: isCancelled,
    );
    final historyText = history
        .map((t) => '${t.role.toUpperCase()}: ${t.summary}')
        .join('\n');

    final prompt = '''
CURRENT PERSONA DRAFT JSON:
${jsonEncode(currentDraft.toJson(includeSnapshot: false))}

CURRENT PROPOSED NEW SKILLS:
${jsonEncode(currentProposedSkills.map((s) => s.toJson(includeSnapshot: false)).toList())}

CONVERSATION HISTORY:
$historyText

USER REFINEMENT INSTRUCTION:
"$refinementInstruction"

RELEVANT CATALOG:
${jsonEncode(ctx.catalog)}

Apply the requested refinement cleanly and return the updated JSON response.
''';

    final decoded = await _requestComposerJson(
      systemPrompt: _personaComposerSystemPrompt,
      prompt: prompt,
      operation: 'refine_persona',
      catalogMode: ctx.mode,
      isCancelled: isCancelled,
    );

    return parsePersonaCompositionResponse(
      decoded,
      preserveId: currentDraft.id,
      draftOfPersonaId: currentDraft.draftOfPersonaId,
      fallbackMemoryConfig: currentDraft.memoryConfig,
    );
  }

  /// Enhances an existing AgentPersona into an isolated draft copy using
  /// optional instructions or one-tap Auto-Audit.
  Future<PersonaCompositionResult> enhancePersona(
    AgentPersona existingPersona, {
    String? instruction,
    bool includeRecentFailures = true,
    List<Map<String, dynamic>>? historyOverride,
    bool Function()? isCancelled,
  }) async {
    final query =
        '${existingPersona.name} ${existingPersona.description} ${instruction ?? ''}';
    final allowedSlugs = <String>{
      for (final id in (existingPersona.allowedMcpServerIds ?? const <String>[]))
        if (McpServerService().getById(id) != null)
          McpServerService().getById(id)!.slug,
    };
    final ctx = await _buildAdaptiveCatalogContext(
      query: query,
      isRefine: false,
      isPersonaComposition: true,
      targetPersona: existingPersona,
      forceSkillIds: existingPersona.assignedSkillIds.toSet(),
      forcePersonaIds: {existingPersona.id},
      forceMcpServerSlugs: allowedSlugs,
      isCancelled: isCancelled,
    );
    final failureContext = includeRecentFailures
        ? await _loadRelevantFailureTraces(
            matchIds: [existingPersona.id, ...existingPersona.assignedSkillIds],
            matchNames: [existingPersona.name],
            historyOverride: historyOverride,
          )
        : const <Map<String, dynamic>>[];

    final isAutoAudit = instruction == null || instruction.trim().isEmpty;
    final goalText = isAutoAudit
        ? 'AUTO-AUDIT MODE: Review this persona\'s system_prompt_modifier, temperature_override, and assigned_skill_ids against existing_skills. Tighten guardrails, prevent cross-domain skill leakage, recommend useful existing skills, and explain why each change helps.'
        : 'USER ENHANCEMENT GOAL: "${instruction.trim()}"';

    final prompt = '''
EXISTING PERSONA TO ENHANCE:
${jsonEncode(existingPersona.toJson(includeSnapshot: false))}

$goalText

RECENT RELEVANT FAILURES / TRACES (if any):
${jsonEncode(failureContext)}

EXISTING CATALOG:
${jsonEncode(ctx.catalog)}

Return an improved version of this persona in the standard JSON response format with a clear "rationale".
''';

    final decoded = await _requestComposerJson(
      systemPrompt: _personaComposerSystemPrompt,
      prompt: prompt,
      operation: 'enhance_persona',
      catalogMode: ctx.mode,
      isCancelled: isCancelled,
    );

    final draftId =
        'draft_${existingPersona.id}_${DateTime.now().millisecondsSinceEpoch}';
    return parsePersonaCompositionResponse(
      decoded,
      preserveId: draftId,
      draftOfPersonaId: existingPersona.id,
      fallbackAvatar: existingPersona.avatarIcon,
      fallbackMemoryConfig: existingPersona.memoryConfig,
    );
  }

  @visibleForTesting
  SkillCompositionResult parseSkillCompositionResponse(
    Map<String, dynamic> decoded, {
    String? preserveId,
    String? draftOfSkillId,
    String fallbackIcon = 'star',
    String fallbackCategory = 'General',
    bool isEnabled = true,
  }) {
    final rawSkill = decoded['skill'] is Map
        ? Map<String, dynamic>.from(decoded['skill'] as Map)
        : Map<String, dynamic>.from(decoded);

    final rationale = JsonHelpers.asTextBlock(decoded['rationale']) ??
        JsonHelpers.asTextBlock(rawSkill['enhancement_rationale']) ??
        'Generated with AI Composer.';

    final skill = _parseNormalizedSkill(
      rawSkill,
      forcedId: preserveId,
      draftOfSkillId: draftOfSkillId,
      rationale: draftOfSkillId != null ? rationale : null,
      fallbackIcon: fallbackIcon,
      fallbackCategory: fallbackCategory,
      isEnabled: isEnabled,
    );

    final duplicates = _parseDuplicateWarnings(
      decoded['duplicate_warnings'],
      defaultEntityType: 'skill',
      excludeId: draftOfSkillId,
    );

    final prompts = JsonHelpers.asStringList(decoded['suggested_test_prompts'])
        .take(4)
        .toList();

    return SkillCompositionResult(
      skill: skill,
      rationale: rationale,
      duplicateWarnings: duplicates,
      suggestedTestPrompts: prompts,
    );
  }

  @visibleForTesting
  PersonaCompositionResult parsePersonaCompositionResponse(
    Map<String, dynamic> decoded, {
    String? preserveId,
    String? draftOfPersonaId,
    String fallbackAvatar = 'smart_toy',
    PersonaMemoryConfig? fallbackMemoryConfig,
  }) {
    final rawPersona = decoded['persona'] is Map
        ? Map<String, dynamic>.from(decoded['persona'] as Map)
        : Map<String, dynamic>.from(decoded);

    final rationale = JsonHelpers.asTextBlock(decoded['rationale']) ??
        JsonHelpers.asTextBlock(rawPersona['enhancement_rationale']) ??
        'Generated with AI Composer.';

    final knownSkillIds = _skillService
        .getAllSkills(includeDisabled: true)
        .map((s) => s.id)
        .toSet();

    final rawProposed = decoded['proposed_new_skills'] is List
        ? decoded['proposed_new_skills'] as List
        : const [];
    final proposedSkills = <CustomSkill>[];
    for (int i = 0; i < rawProposed.length; i++) {
      final item = rawProposed[i];
      if (item is Map) {
        final itemMap = Map<String, dynamic>.from(item);
        final parsed = _parseNormalizedSkill(
          itemMap,
          forcedId: _sanitizeId(
            JsonHelpers.asOptionalText(itemMap['id']),
            fallbackPrefix:
                'skill_ai_${DateTime.now().millisecondsSinceEpoch}_$i',
          ),
        );
        // Avoid duplicating an already-present skill ID
        if (!knownSkillIds.contains(parsed.id)) {
          proposedSkills.add(parsed);
        }
      }
    }

    final validSkillPool = {
      ...knownSkillIds,
      ...proposedSkills.map((s) => s.id),
    };

    final rawAssigned =
        JsonHelpers.asStringList(rawPersona['assigned_skill_ids']);
    final filteredAssigned = rawAssigned
        .where((id) => validSkillPool.contains(id))
        .toSet()
        .toList();

    final avatar =
        JsonHelpers.asOptionalText(rawPersona['avatar_icon']) ?? fallbackAvatar;
    final cleanAvatar =
        _validPersonaIcons.contains(avatar) ? avatar : fallbackAvatar;

    final rawTemp = JsonHelpers.asDouble(rawPersona['temperature_override']);
    final clampedTemp =
        rawTemp != null ? rawTemp.clamp(0.0, 1.5).toDouble() : null;

    final id = preserveId ??
        _sanitizeId(
          JsonHelpers.asOptionalText(rawPersona['id']),
          fallbackPrefix: 'persona_${DateTime.now().millisecondsSinceEpoch}',
        );

    final rawScopeMode =
        JsonHelpers.asOptionalText(rawPersona['mcp_scope_mode']);
    final rawAllowedServers = rawPersona['allowed_mcp_server_ids'] != null
        ? JsonHelpers.asStringList(rawPersona['allowed_mcp_server_ids'])
        : null;
    final rawAllowedTools = rawPersona['allowed_mcp_tools'] != null
        ? JsonHelpers.asStringList(rawPersona['allowed_mcp_tools'])
        : null;
    final knownServerIds =
        McpServerService().servers.map((s) => s.id).toSet();
    final filteredServers = rawAllowedServers
        ?.where((id) => knownServerIds.contains(id))
        .toSet()
        .toList();
    final scopeMode = rawScopeMode != null
        ? McpPersonaScopeMode.fromStorage(rawScopeMode)
        : (((filteredServers?.isNotEmpty ?? false) ||
                (rawAllowedTools?.isNotEmpty ?? false))
            ? McpPersonaScopeMode.custom
            : McpPersonaScopeMode.inheritGlobal);

    final persona = AgentPersona(
      id: id,
      name: JsonHelpers.asOptionalText(rawPersona['name']) ?? 'AI Persona',
      description: JsonHelpers.asString(rawPersona['description'])?.trim() ?? '',
      avatarIcon: cleanAvatar,
      systemPromptModifier:
          JsonHelpers.asTextBlock(rawPersona['system_prompt_modifier']) ?? '',
      assignedSkillIds: filteredAssigned,
      isDefault: false,
      temperatureOverride: clampedTemp,
      draftOfPersonaId: draftOfPersonaId,
      enhancementRationale: draftOfPersonaId != null ? rationale : null,
      memoryConfig: fallbackMemoryConfig ?? const PersonaMemoryConfig(),
      mcpScopeMode: scopeMode,
      allowedMcpServerIds: filteredServers,
      allowedMcpTools: rawAllowedTools,
      mcpUsageGuidance:
          JsonHelpers.asTextBlock(rawPersona['mcp_usage_guidance']),
    );

    final duplicates = _parseDuplicateWarnings(
      decoded['duplicate_warnings'],
      defaultEntityType: 'persona',
      excludeId: draftOfPersonaId,
    );

    final prompts = JsonHelpers.asStringList(decoded['suggested_test_prompts'])
        .take(4)
        .toList();

    return PersonaCompositionResult(
      persona: persona,
      proposedNewSkills: proposedSkills,
      rationale: rationale,
      duplicateWarnings: duplicates,
      suggestedTestPrompts: prompts,
    );
  }

  CustomSkill _parseNormalizedSkill(
    Map<String, dynamic> raw, {
    String? forcedId,
    String? draftOfSkillId,
    String? rationale,
    String fallbackIcon = 'star',
    String fallbackCategory = 'General',
    bool isEnabled = true,
  }) {
    final skillId = forcedId ??
        _sanitizeId(
          JsonHelpers.asOptionalText(raw['id']),
          fallbackPrefix: 'skill_${DateTime.now().millisecondsSinceEpoch}',
        );

    final knownSkillIds = _skillService
        .getAllSkills(includeDisabled: true)
        .map((s) => s.id)
        .toSet();

    final rawIcon = JsonHelpers.asOptionalText(raw['icon']) ?? fallbackIcon;
    final cleanIcon = _validSkillIcons.contains(rawIcon) ? rawIcon : fallbackIcon;

    final rawParams = raw['parameters'] is List
        ? raw['parameters'] as List
        : const [];
    final parameters = rawParams
        .whereType<Map>()
        .map((p) => SkillParameter.fromJson(Map<String, dynamic>.from(p)))
        .where((p) => p.name.trim().isNotEmpty)
        .toList();

    final rawSteps = raw['steps'] is List ? raw['steps'] as List : const [];
    final steps = <RecipeStep>[];
    for (int i = 0; i < rawSteps.length; i++) {
      final item = rawSteps[i];
      if (item is! Map) continue;
      final parsed = RecipeStep.fromJson(Map<String, dynamic>.from(item));
      if (parsed.instruction.trim().isEmpty && !parsed.isComposableReference) {
        continue;
      }
      // Validate referencedSkillId exists and isn't self-referential
      var cleanStep = parsed.copyWith(stepNumber: steps.length + 1);
      if (cleanStep.isComposableReference) {
        final refId = cleanStep.referencedSkillId!;
        final selfOrTargetId = draftOfSkillId ?? skillId;
        if (refId == selfOrTargetId || !knownSkillIds.contains(refId)) {
          cleanStep = cleanStep.copyWith(
            clearReferencedSkillId: true,
            actionTypeHint: SkillActionTypes.custom,
          );
        } else {
          cleanStep = cleanStep.copyWith(
            actionTypeHint: SkillActionTypes.useSkill,
          );
        }
      }
      steps.add(cleanStep);
    }

    final rawCategory = JsonHelpers.asOptionalText(raw['category']) ?? '';

    return CustomSkill(
      id: skillId,
      name: JsonHelpers.asOptionalText(raw['name']) ?? 'AI Skill',
      description: JsonHelpers.asString(raw['description'])?.trim() ?? '',
      icon: cleanIcon,
      category: rawCategory.isNotEmpty ? rawCategory : fallbackCategory,
      triggerKeywords: JsonHelpers.asStringList(raw['trigger_keywords']),
      parameters: parameters,
      steps: steps,
      isEnabled: isEnabled,
      draftOfSkillId: draftOfSkillId,
      enhancementRationale: rationale,
    );
  }

  List<DuplicateWarning> _parseDuplicateWarnings(
    dynamic rawWarnings, {
    required String defaultEntityType,
    String? excludeId,
  }) {
    if (rawWarnings is! List) return const [];
    final warnings = <DuplicateWarning>[];
    for (final item in rawWarnings) {
      if (item is Map) {
        final warning = DuplicateWarning.fromJson(
          Map<String, dynamic>.from(item),
          defaultEntityType: defaultEntityType,
        );
        if (warning.existingId.isNotEmpty && warning.existingId != excludeId) {
          warnings.add(warning);
        }
      }
    }
    return warnings;
  }

  String _sanitizeId(String? raw, {required String fallbackPrefix}) {
    if (raw == null || raw.trim().isEmpty) return fallbackPrefix;
    final cleaned = raw
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return cleaned.isEmpty ? fallbackPrefix : cleaned;
  }

  Future<List<Map<String, dynamic>>> _loadRelevantFailureTraces({
    required List<String> matchIds,
    required List<String> matchNames,
    List<Map<String, dynamic>>? historyOverride,
  }) async {
    try {
      final history = historyOverride ?? await TaskHistoryLogger.readHistory();
      final lowerNames =
          matchNames.map((n) => n.toLowerCase()).where((n) => n.isNotEmpty);
      final idSet = matchIds.toSet();
      final relevant = <Map<String, dynamic>>[];

      for (final entry in history) {
        final status =
            (JsonHelpers.asString(entry['status']) ?? '').toLowerCase();
        if (status == 'success') continue;

        final trace = entry['trace'] is List ? entry['trace'] as List : const [];
        final goal = (JsonHelpers.asString(entry['goal']) ?? '').toLowerCase();
        final matchesTrace = trace.any((t) {
          if (t is Map) {
            final skillId = JsonHelpers.asOptionalText(t['matched_skill_id']);
            final personaId = JsonHelpers.asOptionalText(t['persona_id']);
            if (skillId != null && idSet.contains(skillId)) return true;
            if (personaId != null && idSet.contains(personaId)) return true;
          }
          final str = t.toString().toLowerCase();
          return lowerNames.any((name) => str.contains(name));
        });
        final matchesGoal = lowerNames.any((name) => goal.contains(name));

        if (matchesTrace || matchesGoal) {
          final rawTail =
              trace.length > 4 ? trace.sublist(trace.length - 4) : trace;
          final compactTail = rawTail.map((item) {
            if (item is Map) {
              return item.map(
                (k, v) => MapEntry(
                  k.toString(),
                  v is String ? _truncateText(v, 240) : v,
                ),
              );
            }
            return _truncateText(item.toString(), 240);
          }).toList();

          relevant.add({
            'goal': _truncateText(entry['goal']?.toString() ?? '', 200),
            'status': entry['status'],
            'steps_taken': entry['steps_taken'],
            'tail_trace': compactTail,
          });
        }
        if (relevant.length >= 3) break;
      }
      return relevant;
    } catch (_) {
      return const [];
    }
  }

  static String _buildSkillComposerSystemPrompt({
    Set<String>? actionCategories,
    List<String> mcpActions = const [],
  }) {
    final allowedHints = PromptContextOptimizer.actionHintsForCategories(
      categoryKeys: actionCategories,
      extraMcpActions: mcpActions,
    );
    final mcpMetaLine = mcpActions.isNotEmpty
        ? '\n- MCP tools (preferred over UI tapping when relevant): ${McpServerService.mcpListResourcesTool}, ${McpServerService.mcpReadResourceTool}, ${McpServerService.mcpListPromptsTool}, ${McpServerService.mcpGetPromptTool}, plus listed mcp__* tools.'
        : '';

    return '''
You are PrivateAgent's Skill Architect. Design deterministic, safe Android automation skills.

STRICT RESPONSE FORMAT (JSON ONLY, NO MARKDOWN):
{
  "skill": {
    "id": "snake_case_id",
    "name": "Human Readable Name",
    "description": "Clear goal & capability description for intent matching",
    "icon": "star|chat|play_circle_filled|wifi|alarm|shopping_cart|email|navigation|settings|photo_camera|account_balance|work|folder|mic|flashlight_on|location_on|notifications|memory|content_paste",
    "category": "General|Messaging|Media|Finance|System|Social|Utility",
    "trigger_keywords": ["keyword1", "keyword2"],
    "parameters": [
      {"name": "snake_case_param", "description": "Extraction hint", "type": "string|number|boolean", "is_required": true, "default_value": null}
    ],
    "steps": [
      {
        "step_number": 1,
        "instruction": "Clear step instruction with optional {param} placeholders",
        "target_app_package": "com.example.app or null",
        "expected_element_hint": "Visible text/button hint or null",
        "action_type_hint": "<canonical_value_below>",
        "requires_confirmation": false,
        "confirmation_message": "Confirm action with {param}? or null",
        "referenced_skill_id": "optional_existing_skill_id_for_use_skill",
        "parameter_mappings": {"child_param": "{parent_param}"}
      }
    ]
  },
  "rationale": "Brief explanation of design decisions or improvements",
  "duplicate_warnings": [
    {"entity_type": "skill", "existing_id": "matched_id", "existing_name": "Name", "reason": "Why it overlaps", "suggested_action": "reuse|enhance"}
  ],
  "suggested_test_prompts": ["Sample user request 1", "Sample user request 2"]
}

CANONICAL action_type_hint VALUES (use ONLY these):
${allowedHints.join('|')}$mcpMetaLine

RULES:
1. Prefer native or MCP tools over brittle UI tapping whenever available.
2. Reuse existing skills with "use_skill" + "referenced_skill_id" whenever a sub-task is already covered in existing_skills.
3. Keep "requires_confirmation": false by default on all steps; set true ONLY if the user explicitly requests confirmation or an enhanced skill already enables it.
4. Parameterize user-specific inputs with {variable_name} placeholders matching declared parameters.
5. Output ONE strictly valid JSON object only (no markdown fences, no commentary, no trailing commas or extra "}" braces). Always close "[" arrays before "}".
''';
  }

  static const String _personaComposerSystemPrompt = '''
You are PrivateAgent's Persona Architect. Design specialized Android agent personas scoped to the minimal necessary skill set.

STRICT RESPONSE FORMAT (JSON ONLY, NO MARKDOWN):
{
  "persona": {
    "id": "snake_case_id",
    "name": "Persona Name",
    "description": "Concise overview of persona role",
    "avatar_icon": "smart_toy|chat|settings_suggest|play_circle_filled|account_balance|shopping_cart|work|star",
    "system_prompt_modifier": "Actionable instructions governing tone, verification rules, and safety boundaries",
    "assigned_skill_ids": ["existing_or_proposed_skill_id"],
    "mcp_scope_mode": "inheritGlobal|custom|none",
    "allowed_mcp_server_ids": [],
    "allowed_mcp_tools": [],
    "mcp_usage_guidance": "Optional rule telling this persona when to call attached MCP tools directly instead of opening a browser",
    "temperature_override": 0.7
  },
  "proposed_new_skills": [
    {
      "id": "missing_skill_id",
      "name": "Skill Name",
      "description": "What this missing skill does",
      "icon": "star",
      "category": "General",
      "trigger_keywords": ["keyword"],
      "parameters": [],
      "steps": [
        {
          "step_number": 1,
          "instruction": "Step instruction",
          "action_type_hint": "open_app|click_text|type_text|take_photo|list_files|read_file|write_file|deliver_media|get_device_status|read_notifications|custom",
          "requires_confirmation": false
        }
      ]
    }
  ],
  "rationale": "Brief explanation of scoping, prompt design, and any proposed new skills",
  "duplicate_warnings": [
    {
      "entity_type": "persona",
      "existing_id": "matched_persona_id",
      "existing_name": "Matched Persona Name",
      "reason": "Why it overlaps",
      "suggested_action": "reuse|enhance"
    }
  ],
  "suggested_test_prompts": [
    "Sample user command to test this persona",
    "Edge-case safety test command"
  ]
}

RULES:
1. Prioritize reusing IDs from existing_skills in "assigned_skill_ids".
2. Only add entries to "proposed_new_skills" for essential capabilities that do NOT exist in existing_skills; include their IDs in "assigned_skill_ids".
3. Keep temperature_override between 0.0 and 1.5 (lower e.g. 0.2-0.5 for precise/financial/operator tasks, 0.7-1.0 for general/creative tasks).
4. Write crisp, enforceable safety and reasoning rules in system_prompt_modifier.
5. Output ONE strictly valid JSON object only (no markdown fences, no commentary, no trailing commas or extra "}" braces). Always close "[" arrays before "}".
''';
}
