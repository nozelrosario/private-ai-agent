import 'dart:convert';
import 'dart:developer' as developer;
import '../models/agent_persona.dart';
import '../models/agent_tool.dart';
import '../models/autonomous_routine.dart';
import '../models/custom_skill.dart';
import '../utils/json_helpers.dart';
import 'ai_service.dart';
import 'custom_skill_service.dart';
import 'mcp_server_service.dart';
import 'persona_service.dart';
import 'prompt_context_optimizer.dart';
import 'routine_service.dart';

enum EcosystemIntentType {
  routine,
  skillOrTask,
  directAction,
  mediaShare,
  chat,
}

class PersonaRoutingDecision {
  final AgentPersona persona;
  final bool wasAutoSelected;
  final double confidence;
  final String rationale;
  final EcosystemIntentType intentType;
  final String? matchedRoutineId;
  final String? routineAction; // 'run' | 'enable' | 'disable'
  final String effectiveQuery;
  final bool isTrivialChat;
  final List<String> neededToolCategories;
  final List<String> neededMcpServerSlugs;
  final List<String> candidateSkillIds;
  final bool hasToolScopeSuggestion;

  const PersonaRoutingDecision({
    required this.persona,
    required this.wasAutoSelected,
    this.confidence = 1.0,
    this.rationale = '',
    this.intentType = EcosystemIntentType.chat,
    this.matchedRoutineId,
    this.routineAction,
    required this.effectiveQuery,
    this.isTrivialChat = false,
    this.neededToolCategories = const [],
    this.neededMcpServerSlugs = const [],
    this.candidateSkillIds = const [],
    this.hasToolScopeSuggestion = false,
  });

  /// Converts Stage-1 triage output into a scoped [TaskToolScope] with the
  /// self-healing `request_tools` escape hatch enabled.
  TaskToolScope? toTaskToolScope({bool allowEmptyForChat = true}) {
    if (isTrivialChat ||
        (intentType == EcosystemIntentType.chat && allowEmptyForChat)) {
      return const TaskToolScope.chatOnly();
    }
    if (!hasToolScopeSuggestion) return null;
    final cats = neededToolCategories
        .map(PromptContextOptimizer.normalizeCategoryKey)
        .whereType<String>()
        .toSet();
    final mcpSlugs = neededMcpServerSlugs
        .map((s) => s.trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toSet();
    return TaskToolScope(
      allowedCategoryKeys: cats.isNotEmpty ? cats : null,
      allowedMcpServerSlugs: mcpSlugs,
      includeNativeTools: true,
      includeMcpTools: mcpSlugs.isNotEmpty,
      allowRequestToolsEscapeHatch: true,
    );
  }
}

class PersonaRouterService {
  final AiService _aiService;
  final PersonaService _personaService;
  final CustomSkillService _skillService;
  final RoutineService _routineService;

  PersonaRouterService(
    this._aiService, {
    PersonaService? personaService,
    CustomSkillService? skillService,
    RoutineService? routineService,
  })  : _personaService = personaService ?? PersonaService(),
        _skillService = skillService ?? CustomSkillService(),
        _routineService = routineService ?? RoutineService();

  /// Resolves the best [AgentPersona] and ecosystem intent for [userInput].
  /// Supports explicit mentions (`@Persona ...`, `/persona <name> ...`, `"using <Persona> ..."`),
  /// pinned manual persona mode, fast-path trivial greetings, and LLM-driven catalog routing.
  Future<PersonaRoutingDecision> resolveRequest(
    String userInput, {
    bool forceAuto = false,
  }) async {
    final trimmed = userInput.trim();
    final livePersonas = _personaService.getAllPersonas();
    final fallbackPersona = _personaService.getDefaultFallbackPersona();
    final enabledSkills = _skillService.getAllSkills(
      includeDisabled: false,
      includeDrafts: false,
    );
    final routines = _routineService.getAllRoutines();

    if (livePersonas.isEmpty) {
      return PersonaRoutingDecision(
        persona: fallbackPersona,
        wasAutoSelected: false,
        rationale: 'Default fallback persona',
        effectiveQuery: trimmed,
      );
    }

    // 1. Explicit persona override syntax in user message
    final explicit = extractExplicitPersona(trimmed, livePersonas);
    if (explicit != null) {
      return PersonaRoutingDecision(
        persona: explicit.persona,
        wasAutoSelected: false,
        confidence: 1.0,
        rationale: 'Explicitly specified "${explicit.persona.name}"',
        intentType: _heuristicIntentType(explicit.cleanedQuery),
        effectiveQuery: explicit.cleanedQuery.isEmpty ? trimmed : explicit.cleanedQuery,
      );
    }

    // 2. Respect manual persona pin if Auto mode is disabled
    if (!forceAuto && !_personaService.isAutoPersonaMode) {
      final pinned = _personaService.getActivePersona();
      return PersonaRoutingDecision(
        persona: pinned,
        wasAutoSelected: false,
        confidence: 1.0,
        rationale: 'Pinned persona "${pinned.name}"',
        intentType: _heuristicIntentType(trimmed),
        effectiveQuery: trimmed,
      );
    }

    // 3. Fast-path trivial greetings/acknowledgements -> default General persona
    if (_isTrivialGreeting(trimmed)) {
      return PersonaRoutingDecision(
        persona: fallbackPersona,
        wasAutoSelected: true,
        confidence: 0.95,
        rationale: 'General conversation greeting',
        intentType: EcosystemIntentType.chat,
        effectiveQuery: trimmed,
        isTrivialChat: true,
        hasToolScopeSuggestion: true,
      );
    }

    // 4. LLM-assisted ecosystem & persona determination
    if (_aiService.isConfigured) {
      try {
        final llmDecision = await _routeWithLlm(
          trimmed,
          livePersonas: livePersonas,
          fallbackPersona: fallbackPersona,
          enabledSkills: enabledSkills,
          routines: routines,
        );
        if (llmDecision != null) {
          return llmDecision;
        }
      } catch (e) {
        developer.log(
          'PersonaRouterService LLM fallback: $e',
          name: 'PersonaRouter',
        );
      }
    }

    // 5. Deterministic keyword fallback if offline or LLM call fails
    return _heuristicFallback(
      trimmed,
      livePersonas: livePersonas,
      fallbackPersona: fallbackPersona,
      enabledSkills: enabledSkills,
      routines: routines,
    );
  }

  /// Zero-HTTP deterministic persona routing for offline regression checks.
  ///
  /// Explicitly bypasses live persona pinning and LLM routing, allowing candidate
  /// swaps via [personasOverride] and [skillsOverride].
  PersonaRoutingDecision resolveOfflineHeuristic(
    String userInput, {
    List<AgentPersona>? personasOverride,
    List<CustomSkill>? skillsOverride,
    List<AutonomousRoutine>? routinesOverride,
  }) {
    final trimmed = userInput.trim();
    final livePersonas = personasOverride ?? _personaService.getAllPersonas();
    final fallbackPersona = (personasOverride != null && personasOverride.isNotEmpty)
        ? personasOverride.firstWhere(
            (p) => p.isDefault,
            orElse: () => personasOverride.first,
          )
        : _personaService.getDefaultFallbackPersona();
    final enabledSkills = skillsOverride ??
        _skillService.getAllSkills(
          includeDisabled: false,
          includeDrafts: false,
        );
    final routines = routinesOverride ?? _routineService.getAllRoutines();

    if (livePersonas.isEmpty) {
      return PersonaRoutingDecision(
        persona: fallbackPersona,
        wasAutoSelected: false,
        rationale: 'Default fallback persona',
        effectiveQuery: trimmed,
      );
    }

    final explicit = extractExplicitPersona(trimmed, livePersonas);
    if (explicit != null) {
      return PersonaRoutingDecision(
        persona: explicit.persona,
        wasAutoSelected: false,
        confidence: 1.0,
        rationale: 'Explicitly specified "${explicit.persona.name}"',
        intentType: _heuristicIntentType(explicit.cleanedQuery),
        effectiveQuery:
            explicit.cleanedQuery.isEmpty ? trimmed : explicit.cleanedQuery,
      );
    }

    if (_isTrivialGreeting(trimmed)) {
      return PersonaRoutingDecision(
        persona: fallbackPersona,
        wasAutoSelected: true,
        confidence: 0.95,
        rationale: 'General conversation greeting',
        intentType: EcosystemIntentType.chat,
        effectiveQuery: trimmed,
        isTrivialChat: true,
        hasToolScopeSuggestion: true,
      );
    }

    return _heuristicFallback(
      trimmed,
      livePersonas: livePersonas,
      fallbackPersona: fallbackPersona,
      enabledSkills: enabledSkills,
      routines: routines,
    );
  }

  /// Extracts an explicit persona prefix or phrase if present.
  static ({AgentPersona persona, String cleanedQuery})? extractExplicitPersona(
    String input,
    List<AgentPersona> personas,
  ) {
    final trimmed = input.trim();
    if (trimmed.isEmpty || personas.isEmpty) return null;

    final sorted = List<AgentPersona>.from(personas)
      ..sort((a, b) => b.name.length.compareTo(a.name.length));

    // Check `@PersonaName ...` or `@persona_id ...`
    if (trimmed.startsWith('@')) {
      final afterAt = trimmed.substring(1).trimLeft();
      for (final p in sorted) {
        final candidates = [p.name, p.id];
        for (final cand in candidates) {
          final lowerCand = cand.toLowerCase();
          if (afterAt.toLowerCase().startsWith(lowerCand)) {
            final rest = afterAt.substring(cand.length).trim();
            final cleaned = rest.replaceFirst(RegExp(r'^[,:\-]\s*'), '').trim();
            return (persona: p, cleanedQuery: cleaned);
          }
        }
      }
    }

    // Check phrases like "use <Persona> to ...", "using <Persona>: ...", "as <Persona>, ..."
    final phraseMatch = RegExp(
      r'^(?:use|using|with|as|switch to)\s+(?:the\s+)?(.+?)(?:\s+persona)?(?:\s+to\s+|\s*[:,\-]\s*)(.+)$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (phraseMatch != null) {
      final candidateName = phraseMatch.group(1)!.trim().toLowerCase();
      final body = phraseMatch.group(2)!.trim();
      for (final p in sorted) {
        if (p.name.toLowerCase() == candidateName ||
            p.id.toLowerCase() == candidateName) {
          return (persona: p, cleanedQuery: body);
        }
      }
    }

    return null;
  }

  Future<PersonaRoutingDecision?> _routeWithLlm(
    String query, {
    required List<AgentPersona> livePersonas,
    required AgentPersona fallbackPersona,
    required List<CustomSkill> enabledSkills,
    required List<AutonomousRoutine> routines,
  }) async {
    final lowerQuery = query.toLowerCase();
    final skillMap = {for (final s in enabledSkills) s.id: s};
    final mcpService = McpServerService();
    final origin = TaskOriginContext.homeChat();
    final eligibleServerSlugs = <String>{};

    final personaCatalog = livePersonas.map((p) {
      final assignedSkills = p.assignedSkillIds
          .map((id) => skillMap[id])
          .whereType<CustomSkill>()
          .toList();
      final slicedSkills = PromptContextOptimizer.selectRelevantSkills(
        query,
        assignedSkills,
        maxFull: 8,
      );
      final scopedSummaries = slicedSkills.top
          .map((s) => '${s.id}: ${s.name}')
          .toList();
      final eligibleServers =
          mcpService.eligibleServers(persona: p, origin: origin);
      final mcpFingerprints = <String>[];
      for (final srv in eligibleServers) {
        final fp = mcpService.getServerCapabilityFingerprint(
          srv,
          persona: p,
          origin: origin,
        );
        if (fp.isNotEmpty) {
          eligibleServerSlugs.add(srv.slug);
          mcpFingerprints.add(fp);
        }
      }
      final descShort = p.description.trim().length > 100
          ? '${p.description.trim().substring(0, 97)}...'
          : p.description.trim();
      return {
        'id': p.id,
        'name': p.name,
        'desc': descShort,
        if (p.id == fallbackPersona.id) 'default': true,
        if (scopedSummaries.isNotEmpty) 'skills': scopedSummaries,
        if (slicedSkills.rest.isNotEmpty)
          'more_skills': slicedSkills.rest.length,
        if (mcpFingerprints.isNotEmpty) 'mcp': mcpFingerprints,
        if (p.mcpUsageGuidance != null && p.mcpUsageGuidance!.trim().isNotEmpty)
          'mcp_hint': p.mcpUsageGuidance!.trim().length > 120
              ? '${p.mcpUsageGuidance!.trim().substring(0, 117)}...'
              : p.mcpUsageGuidance!.trim(),
      };
    }).toList();

    final mentionsRoutineManagement = lowerQuery.contains('routine') ||
        lowerQuery.contains('enable') ||
        lowerQuery.contains('resume') ||
        lowerQuery.contains('turn on') ||
        lowerQuery.contains('disable') ||
        lowerQuery.contains('pause');
    final routineCatalog = routines
        .where((r) => r.isEnabled || mentionsRoutineManagement)
        .take(15)
        .map((r) => {
              'id': r.id,
              'name': r.name,
              'persona_id': r.personaId,
              if (!r.isEnabled) 'enabled': false,
            })
        .toList();

    const systemPrompt = '''
You are PrivateAgent's Stage-1 Ecosystem Triage Router.
Given a user request and compact indexes of Personas, enabled Routines, native tool categories, and MCP servers, return ONLY a JSON object deciding:
1. "persona_id": best persona (match domain skills/mcp/mcp_hint first, else default persona).
2. "intent_type":
   - "routine": trigger, run, enable, or disable a listed routine.
   - "media_share": take photo/selfie, record audio, screenshot, or send/share device photo/video/audio/file.
   - "skill_or_task": live MCP lookup, multi-step automation, filesystem, notifications/SMS/call-log, device status/location, or custom skill.
   - "direct_action": single simple action (open app, call, SMS, alarm, volume, brightness, flashlight, Wi-Fi/BT/ringer/DND, clipboard, lock screen).
   - "chat": pure conversation/Q&A needing NO live external tool or device action.
3. "needed_tool_categories": subset of ["files_media","camera_hardware","device_telemetry","personal_os"] actually needed (empty [] for pure chat).
4. "needed_mcp_servers": subset of eligible MCP server slugs listed under personas' "mcp" entries that are relevant to this request (empty [] if none).
5. "candidate_skill_ids": up to 3 skill IDs from the chosen persona's "skills" matching this request (empty [] if none).

JSON ONLY:
{
  "persona_id": "id",
  "confidence": 0.9,
  "rationale": "1 short sentence",
  "intent_type": "routine|skill_or_task|direct_action|media_share|chat",
  "matched_routine_id": null,
  "routine_action": null,
  "needed_tool_categories": [],
  "needed_mcp_servers": [],
  "candidate_skill_ids": []
}
''';

    final prompt = '''
USER REQUEST: "$query"
PERSONAS:
${jsonEncode(personaCatalog)}
${routineCatalog.isNotEmpty ? 'ROUTINES:\n${jsonEncode(routineCatalog)}' : ''}
''';

    final decoded = await _aiService.sendStructuredJsonRequest(
      systemPrompt: systemPrompt,
      prompt: prompt,
      minMaxTokens: 512,
      temperatureOverride: 0.15,
      maxRetries: 1,
      stream: true,
    );

    final pickedId = JsonHelpers.asOptionalText(decoded['persona_id']);
    final matchedRoutineId =
        JsonHelpers.asOptionalText(decoded['matched_routine_id']);
    final routineAction =
        JsonHelpers.asOptionalText(decoded['routine_action'])?.toLowerCase();
    final confidence =
        (JsonHelpers.asDouble(decoded['confidence']) ?? 0.75).clamp(0.0, 1.0);
    final rationale = JsonHelpers.asOptionalText(decoded['rationale']) ??
        'Matched based on task domain and available skills.';
    final intent = _parseIntentType(
      JsonHelpers.asOptionalText(decoded['intent_type']),
      query,
    );

    final parsedCategories =
        JsonHelpers.asStringList(decoded['needed_tool_categories'])
            .map(PromptContextOptimizer.normalizeCategoryKey)
            .whereType<String>()
            .toSet()
            .toList();
    final parsedMcpSlugs =
        JsonHelpers.asStringList(decoded['needed_mcp_servers'])
            .map((s) => s.trim().toLowerCase())
            .where((s) => eligibleServerSlugs.isEmpty || eligibleServerSlugs.contains(s))
            .toSet()
            .toList();
    final parsedSkillIds = JsonHelpers.asStringList(decoded['candidate_skill_ids'])
        .where((id) => skillMap.containsKey(id))
        .take(5)
        .toList();

    final hasScope = decoded.containsKey('needed_tool_categories') ||
        decoded.containsKey('needed_mcp_servers') ||
        intent == EcosystemIntentType.chat;

    AutonomousRoutine? matchedRoutine;
    if (matchedRoutineId != null) {
      for (final r in routines) {
        if (r.id == matchedRoutineId) {
          matchedRoutine = r;
          break;
        }
      }
    }

    AgentPersona chosen = fallbackPersona;
    if (pickedId != null) {
      for (final p in livePersonas) {
        if (p.id == pickedId) {
          chosen = p;
          break;
        }
      }
    }
    if (matchedRoutine != null && intent == EcosystemIntentType.routine) {
      for (final p in livePersonas) {
        if (p.id == matchedRoutine.personaId) {
          chosen = p;
          break;
        }
      }
    }

    return PersonaRoutingDecision(
      persona: chosen,
      wasAutoSelected: true,
      confidence: confidence,
      rationale: rationale,
      intentType: intent,
      matchedRoutineId: matchedRoutine?.id,
      routineAction: matchedRoutine != null ? (routineAction ?? 'run') : null,
      effectiveQuery: query,
      neededToolCategories: parsedCategories,
      neededMcpServerSlugs: parsedMcpSlugs,
      candidateSkillIds: parsedSkillIds,
      hasToolScopeSuggestion: hasScope,
    );
  }

  PersonaRoutingDecision _heuristicFallback(
    String query, {
    required List<AgentPersona> livePersonas,
    required AgentPersona fallbackPersona,
    required List<CustomSkill> enabledSkills,
    required List<AutonomousRoutine> routines,
  }) {
    final lower = query.toLowerCase();
    final skillMap = {for (final s in enabledSkills) s.id: s};

    // Check routine match first
    if (lower.contains('routine') || lower.contains('macro')) {
      for (final r in routines) {
        if (lower.contains(r.name.toLowerCase()) ||
            lower.contains(r.id.toLowerCase())) {
          final routinePersona = livePersonas.firstWhere(
            (p) => p.id == r.personaId,
            orElse: () => fallbackPersona,
          );
          final action = lower.contains('disable') || lower.contains('pause')
              ? 'disable'
              : (lower.contains('enable') || lower.contains('resume')
                  ? 'enable'
                  : 'run');
          return PersonaRoutingDecision(
            persona: routinePersona,
            wasAutoSelected: true,
            confidence: 0.85,
            rationale: 'Matched routine "${r.name}"',
            intentType: EcosystemIntentType.routine,
            matchedRoutineId: r.id,
            routineAction: action,
            effectiveQuery: query,
          );
        }
      }
    }

    AgentPersona best = fallbackPersona;
    int bestScore = 0;

    for (final p in livePersonas) {
      int score = 0;
      final mcpTexts = McpServerService().personaMcpSearchTexts(p);
      final tokens = <String>{
        ..._tokenize(p.name),
        ..._tokenize(p.description),
        for (final mcpText in mcpTexts) ..._tokenize(mcpText),
        for (final sid in p.assignedSkillIds)
          if (skillMap.containsKey(sid)) ...[
            ..._tokenize(skillMap[sid]!.name),
            ...skillMap[sid]!
                .triggerKeywords
                .map((k) => k.trim().toLowerCase()),
          ],
      };

      for (final tok in tokens) {
        if (tok.length >= 3 && lower.contains(tok)) {
          score += 2;
        }
      }
      if (score > bestScore && p.id != fallbackPersona.id) {
        bestScore = score;
        best = p;
      }
    }

    final inferredCats = PromptContextOptimizer.inferToolCategories(query);
    final eligibleMcpTools = McpServerService().eligibleTools(
      persona: best,
      origin: TaskOriginContext.homeChat(),
    );
    final inferredMcpSlugs = PromptContextOptimizer.inferMcpServerSlugs(
      query,
      eligibleMcpTools,
    );

    return PersonaRoutingDecision(
      persona: best,
      wasAutoSelected: true,
      confidence: bestScore > 0 ? 0.7 : 0.5,
      rationale: bestScore > 0
          ? 'Matched "${best.name}" via skill and domain keywords'
          : 'Default fallback persona',
      intentType: _heuristicIntentType(query),
      effectiveQuery: query,
      neededToolCategories: inferredCats.toList(),
      neededMcpServerSlugs: inferredMcpSlugs.toList(),
      hasToolScopeSuggestion:
          inferredCats.isNotEmpty || inferredMcpSlugs.isNotEmpty,
    );
  }

  static EcosystemIntentType _parseIntentType(String? raw, String query) {
    switch (raw?.trim().toLowerCase()) {
      case 'routine':
        return EcosystemIntentType.routine;
      case 'media_share':
        return EcosystemIntentType.mediaShare;
      case 'skill_or_task':
        return EcosystemIntentType.skillOrTask;
      case 'direct_action':
        return EcosystemIntentType.directAction;
      case 'chat':
        return EcosystemIntentType.chat;
      default:
        return _heuristicIntentType(query);
    }
  }

  static EcosystemIntentType _heuristicIntentType(String query) {
    final lower = query.toLowerCase();
    if (lower.contains('screenshot') ||
        lower.contains('take a photo') ||
        lower.contains('take photo') ||
        lower.contains('click a photo') ||
        lower.contains('selfie') ||
        lower.contains('record audio') ||
        lower.contains('send me the photo') ||
        lower.contains('send photo') ||
        lower.contains('send image') ||
        lower.contains('send video') ||
        lower.contains('send the video') ||
        lower.contains('send file') ||
        lower.contains('send document') ||
        lower.contains('latest photo') ||
        lower.contains('latest video')) {
      return EcosystemIntentType.mediaShare;
    }
    if (lower.contains('open ') ||
        lower.contains('whatsapp') ||
        lower.contains('send ') ||
        lower.contains('call ') ||
        lower.contains('alarm') ||
        lower.contains('youtube') ||
        lower.contains('wifi') ||
        lower.contains('wi-fi') ||
        lower.contains('bluetooth') ||
        lower.contains('brightness') ||
        lower.contains('volume') ||
        lower.contains('flashlight') ||
        lower.contains('torch') ||
        lower.contains('battery') ||
        lower.contains('location') ||
        lower.contains('notification') ||
        lower.contains('clipboard') ||
        lower.contains('file') ||
        lower.contains('read ') ||
        lower.contains('write ') ||
        lower.contains('check ')) {
      return EcosystemIntentType.skillOrTask;
    }
    return EcosystemIntentType.chat;
  }

  static bool _isTrivialGreeting(String input) {
    final clean = input.trim().toLowerCase().replaceAll(RegExp(r'[!?.]+$'), '');
    if (clean.isEmpty || clean.length > 18) return false;
    const greetings = {
      'hi',
      'hi there',
      'hello',
      'hello there',
      'hey',
      'hey there',
      'ok',
      'okay',
      'thanks',
      'thank you',
      'ty',
      'cool',
      'nice',
      'got it',
      'yes',
      'no',
      'bye',
      'good morning',
      'good evening',
      'good night',
    };
    return greetings.contains(clean);
  }

  static Iterable<String> _tokenize(String text) {
    return text
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.length >= 3);
  }
}
