import '../models/agent_persona.dart';
import '../models/custom_skill.dart';
import '../models/mcp_server.dart';
import 'mcp_server_service.dart';

/// Immutable tool-visibility filter applied consistently across Agent Mode,
/// TaskExecutor, Routine execution, and AI Composer prompts.
///
/// Leaving [allowedCategoryKeys] or [allowedMcpServerSlugs] as `null` means
/// "include all eligible"; providing an empty set means "include none".
class TaskToolScope {
  final Set<String>? allowedCategoryKeys;
  final Set<String>? allowedMcpServerSlugs;
  final Set<String>? allowedMcpToolNames;
  final bool includeNativeTools;
  final bool includeMcpTools;
  final bool compactMcpIndexOnly;
  final bool allowRequestToolsEscapeHatch;

  const TaskToolScope({
    this.allowedCategoryKeys,
    this.allowedMcpServerSlugs,
    this.allowedMcpToolNames,
    this.includeNativeTools = true,
    this.includeMcpTools = true,
    this.compactMcpIndexOnly = false,
    this.allowRequestToolsEscapeHatch = true,
  });

  const TaskToolScope.chatOnly()
      : allowedCategoryKeys = const <String>{},
        allowedMcpServerSlugs = const <String>{},
        allowedMcpToolNames = null,
        includeNativeTools = false,
        includeMcpTools = false,
        compactMcpIndexOnly = false,
        allowRequestToolsEscapeHatch = false;

  const TaskToolScope.full()
      : allowedCategoryKeys = null,
        allowedMcpServerSlugs = null,
        allowedMcpToolNames = null,
        includeNativeTools = true,
        includeMcpTools = true,
        compactMcpIndexOnly = false,
        allowRequestToolsEscapeHatch = false;

  bool allowsCategoryKey(String categoryKey) {
    if (!includeNativeTools) return false;
    final allowed = allowedCategoryKeys;
    if (allowed == null) return true;
    return allowed.contains(categoryKey);
  }

  bool allowsMcpServerSlug(String slug) {
    if (!includeMcpTools) return false;
    final allowed = allowedMcpServerSlugs;
    if (allowed == null) return true;
    return allowed.contains(slug);
  }

  bool allowsMcpTool(String serverSlug, String exposedName, String rawName) {
    if (!allowsMcpServerSlug(serverSlug)) return false;
    final allowedTools = allowedMcpToolNames;
    if (allowedTools == null) return true;
    return allowedTools.contains(exposedName) ||
        allowedTools.contains(rawName) ||
        allowedTools.contains('mcp__${serverSlug}__$rawName');
  }

  /// Returns an expanded copy after the model invokes `request_tools`.
  TaskToolScope expand({
    Iterable<String> categories = const [],
    Iterable<String> mcpServerSlugs = const [],
    bool includeAllNative = false,
    bool includeAllMcp = false,
  }) {
    final normCats = categories
        .map(PromptContextOptimizer.normalizeCategoryKey)
        .whereType<String>()
        .toSet();
    final normSlugs = mcpServerSlugs
        .map((s) => s.trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toSet();

    Set<String>? nextCategories;
    bool nextIncludeNative = includeNativeTools;
    if (includeAllNative) {
      nextCategories = null;
      nextIncludeNative = true;
    } else if (normCats.isNotEmpty) {
      nextIncludeNative = true;
      if (allowedCategoryKeys == null) {
        nextCategories = null;
      } else {
        nextCategories = {...allowedCategoryKeys!, ...normCats};
      }
    } else {
      nextCategories = allowedCategoryKeys;
    }

    Set<String>? nextServers;
    bool nextIncludeMcp = includeMcpTools;
    bool nextCompactIndex = compactMcpIndexOnly;
    Set<String>? nextMcpTools = allowedMcpToolNames;
    if (includeAllMcp) {
      nextServers = null;
      nextMcpTools = null;
      nextIncludeMcp = true;
      nextCompactIndex = false;
    } else if (normSlugs.isNotEmpty) {
      nextIncludeMcp = true;
      nextCompactIndex = false;
      nextMcpTools = null; // Hydrate all eligible tools on newly unlocked servers
      if (allowedMcpServerSlugs == null) {
        nextServers = null;
      } else {
        nextServers = {...allowedMcpServerSlugs!, ...normSlugs};
      }
    } else {
      nextServers = allowedMcpServerSlugs;
    }

    return TaskToolScope(
      allowedCategoryKeys: nextCategories,
      allowedMcpServerSlugs: nextServers,
      allowedMcpToolNames: nextMcpTools,
      includeNativeTools: nextIncludeNative,
      includeMcpTools: nextIncludeMcp,
      compactMcpIndexOnly: nextCompactIndex,
      allowRequestToolsEscapeHatch: allowRequestToolsEscapeHatch,
    );
  }

  Map<String, dynamic> toDebugMap() => {
        'include_native_tools': includeNativeTools,
        if (allowedCategoryKeys != null)
          'allowed_categories': allowedCategoryKeys!.toList()..sort(),
        'include_mcp_tools': includeMcpTools,
        if (allowedMcpServerSlugs != null)
          'allowed_mcp_servers': allowedMcpServerSlugs!.toList()..sort(),
        if (allowedMcpToolNames != null)
          'allowed_mcp_tools': allowedMcpToolNames!.toList()..sort(),
        'compact_mcp_index_only': compactMcpIndexOnly,
      };
}

class ScoredCatalogSlice<T> {
  final List<T> top;
  final List<T> rest;

  const ScoredCatalogSlice({
    required this.top,
    required this.rest,
  });
}

class _ScoredItem<T> {
  final T item;
  final double score;

  const _ScoredItem(this.item, this.score);
}

/// Shared deterministic relevance scorer, capability fingerprint formatter,
/// category mapper, and adaptive 2-stage threshold helper used across
/// [PersonaRouterService], [SkillRouterService], [AgentToolRegistry],
/// [TaskExecutor], [LlmComposerService], [HomeScreen], and [TelegramService].
class PromptContextOptimizer {
  PromptContextOptimizer._();

  // ─── Adaptive 2-stage thresholds ────────────────────────────────────
  static const int largeSkillCatalogThreshold = 12;
  static const int largeMcpToolThreshold = 16;
  static const int largeCatalogCharThreshold = 6000;

  // ─── Selection caps ──────────────────────────────────────────────────
  static const int composerTopSkills = 8;
  static const int composerTopPersonas = 6;
  static const int composerTopMcpTools = 12;
  static const int routerSkillPrefilterThreshold = 12;
  static const int chatScopedSkillCap = 10;

  // ─── Canonical native tool categories (aligned with AgentToolDefinition) ──
  static const String catFilesMedia = 'files_media';
  static const String catCameraHardware = 'camera_hardware';
  static const String catDeviceTelemetry = 'device_telemetry';
  static const String catPersonalOs = 'personal_os';

  static const List<String> allCategoryKeys = [
    catFilesMedia,
    catCameraHardware,
    catDeviceTelemetry,
    catPersonalOs,
  ];

  static const Map<String, String> categoryKeyToLabel = {
    catFilesMedia: 'File System & Media',
    catCameraHardware: 'Camera & Hardware',
    catDeviceTelemetry: 'Device Telemetry & Controls',
    catPersonalOs: 'Personal Info & OS',
  };

  static const Map<String, String> categoryLabelToKey = {
    'File System & Media': catFilesMedia,
    'Camera & Hardware': catCameraHardware,
    'Device Telemetry & Controls': catDeviceTelemetry,
    'Personal Info & OS': catPersonalOs,
  };

  static const Map<String, List<String>> _categoryActionHints = {
    catFilesMedia: [
      SkillActionTypes.listFiles,
      SkillActionTypes.readFile,
      SkillActionTypes.writeFile,
      SkillActionTypes.deleteFile,
      SkillActionTypes.queryMedia,
      SkillActionTypes.deliverMedia,
    ],
    catCameraHardware: [
      SkillActionTypes.takePhoto,
      SkillActionTypes.recordAudio,
      SkillActionTypes.toggleFlashlight,
      SkillActionTypes.takeScreenshot,
    ],
    catDeviceTelemetry: [
      SkillActionTypes.getDeviceStatus,
      SkillActionTypes.getLocation,
      SkillActionTypes.clipboardRead,
      SkillActionTypes.clipboardWrite,
      SkillActionTypes.setVolume,
      SkillActionTypes.setBrightness,
      SkillActionTypes.setAlarm,
      SkillActionTypes.setTimer,
      SkillActionTypes.toggleWifi,
      SkillActionTypes.toggleBluetooth,
      SkillActionTypes.setRingerMode,
      SkillActionTypes.setDnd,
    ],
    catPersonalOs: [
      SkillActionTypes.readNotifications,
      SkillActionTypes.readSms,
      SkillActionTypes.readCallLog,
      SkillActionTypes.listInstalledApps,
      SkillActionTypes.searchContact,
      SkillActionTypes.createContact,
      SkillActionTypes.runAdbCommand,
    ],
  };

  static const List<String> coreUiActionHints = [
    SkillActionTypes.openApp,
    SkillActionTypes.clickText,
    SkillActionTypes.clickAt,
    SkillActionTypes.typeText,
    SkillActionTypes.pressEnter,
    SkillActionTypes.scroll,
    SkillActionTypes.swipe,
    SkillActionTypes.pressBack,
    SkillActionTypes.pressHome,
    SkillActionTypes.wait,
  ];

  static const Map<String, Set<String>> _categoryKeywords = {
    catFilesMedia: {
      'file',
      'files',
      'folder',
      'workspace',
      'download',
      'downloads',
      'document',
      'documents',
      'pdf',
      'note',
      'notes',
      'txt',
      'csv',
      'json',
      'save',
      'write',
      'read',
      'delete',
      'media',
      'gallery',
      'video',
      'videos',
      'photo',
      'photos',
      'image',
      'picture',
      'audio',
      'music',
      'recording',
      'share',
      'send',
      'deliver',
      'upload',
      'attachment',
      'saf',
      'log',
    },
    catCameraHardware: {
      'photo',
      'picture',
      'selfie',
      'camera',
      'snap',
      'capture',
      'shoot',
      'record',
      'audio',
      'mic',
      'microphone',
      'voice',
      'clip',
      'sound',
      'flashlight',
      'torch',
      'light',
      'screenshot',
      'screen',
      'deliver',
      'send',
      'share',
    },
    catDeviceTelemetry: {
      'battery',
      'charge',
      'charging',
      'storage',
      'ram',
      'memory',
      'status',
      'health',
      'network',
      'location',
      'gps',
      'coordinates',
      'where',
      'address',
      'clipboard',
      'copy',
      'paste',
      'volume',
      'sound',
      'loud',
      'mute',
      'brightness',
      'dim',
      'alarm',
      'wake',
      'timer',
      'countdown',
      'wifi',
      'wi-fi',
      'internet',
      'bluetooth',
      'ringer',
      'vibrate',
      'silent',
      'dnd',
      'disturb',
      'settings',
      'system',
      'hardware',
      'torch',
    },
    catPersonalOs: {
      'notification',
      'notifications',
      'alert',
      'alerts',
      'unread',
      'sms',
      'text',
      'texts',
      'message',
      'messages',
      'inbox',
      'call',
      'calls',
      'missed',
      'dial',
      'phone',
      'contact',
      'contacts',
      'number',
      'email',
      'app',
      'apps',
      'installed',
      'package',
      'adb',
      'shell',
      'shizuku',
      'command',
    },
  };

  static const Set<String> _stopWords = {
    'the',
    'and',
    'for',
    'with',
    'from',
    'that',
    'this',
    'into',
    'your',
    'have',
    'will',
    'then',
    'when',
    'what',
    'which',
    'please',
    'make',
    'open',
    'create',
    'skill',
    'persona',
    'agent',
    'task',
    'user',
    'using',
    'want',
    'need',
    'help',
    'about',
    'also',
    'like',
    'just',
    'can',
    'you',
    'me',
    'my',
    'to',
    'of',
    'in',
    'on',
    'at',
    'by',
    'is',
    'it',
    'or',
    'as',
    'be',
    'an',
  };

  static final Map<String, String> _actionToCategoryKey = {
    for (final entry in _categoryActionHints.entries)
      for (final action in entry.value) action: entry.key,
  };

  /// Rough token estimator (~4 chars per token).
  static int estimateTokens(String text) =>
      text.isEmpty ? 0 : (text.length / 4).ceil();

  /// Maps either a human category label (`"Camera & Hardware"`) or key
  /// (`"camera_hardware"`) to its canonical key, or `null` if unknown.
  static String? normalizeCategoryKey(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (categoryKeyToLabel.containsKey(trimmed)) return trimmed;
    final fromLabel = categoryLabelToKey[trimmed];
    if (fromLabel != null) return fromLabel;
    final lower = trimmed.toLowerCase();
    for (final entry in categoryKeyToLabel.entries) {
      final keyLower = entry.key.toLowerCase();
      final labelLower = entry.value.toLowerCase();
      if (lower == keyLower ||
          lower == labelLower ||
          labelLower.contains(lower) ||
          lower.contains(keyLower)) {
        return entry.key;
      }
    }
    if (lower.contains('file') || lower.contains('media')) return catFilesMedia;
    if (lower.contains('cam') || lower.contains('hardware') || lower.contains('torch')) {
      return catCameraHardware;
    }
    if (lower.contains('telemetry') || lower.contains('control') || lower.contains('device')) {
      return catDeviceTelemetry;
    }
    if (lower.contains('personal') || lower.contains('notif') || lower.contains('sms') || lower.contains('os')) {
      return catPersonalOs;
    }
    return null;
  }

  static String categoryKeyForLabel(String label) =>
      categoryLabelToKey[label] ?? normalizeCategoryKey(label) ?? label;

  static String? categoryKeyForAction(String action) =>
      _actionToCategoryKey[action.trim()];

  /// Derives canonical native category keys referenced by recipe [actionHints].
  static Set<String> categoriesForActionHints(Iterable<String> actionHints) {
    final out = <String>{};
    for (final raw in actionHints) {
      final key = categoryKeyForAction(raw);
      if (key != null) {
        out.add(key);
      }
      // Capture actions commonly pair with deliver_media.
      if (raw == SkillActionTypes.takePhoto ||
          raw == SkillActionTypes.recordAudio ||
          raw == SkillActionTypes.takeScreenshot) {
        out.add(catFilesMedia);
      }
    }
    return out;
  }

  /// Returns canonical `action_type_hint` values for [categoryKeys] plus core
  /// UI actions, composition hints, and optional MCP tool names.
  static List<String> actionHintsForCategories({
    Set<String>? categoryKeys,
    Iterable<String> extraMcpActions = const [],
    bool includeHitl = false,
  }) {
    final keys = categoryKeys ?? allCategoryKeys.toSet();
    final out = <String>[
      ...coreUiActionHints,
      if (includeHitl) ...[
        SkillActionTypes.notifyUser,
        SkillActionTypes.askHuman,
      ],
      for (final key in allCategoryKeys)
        if (keys.contains(key)) ...?_categoryActionHints[key],
      ...extraMcpActions,
      SkillActionTypes.useSkill,
      SkillActionTypes.custom,
    ];
    return out.toSet().toList(growable: false);
  }

  /// Tokenizes [text] into lowercased alphanumeric keywords excluding stop words.
  static Set<String> tokenize(String text) {
    if (text.trim().isEmpty) return const <String>{};
    return text
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_]+'), ' ')
        .split(RegExp(r'\s+'))
        .where((t) => t.length >= 2 && !_stopWords.contains(t))
        .toSet();
  }

  /// Computes a lightweight lexical overlap score between [queryTokens] and [targetText].
  static double scoreTextOverlap(
    Set<String> queryTokens,
    Iterable<String> targetFields, {
    String rawQueryLower = '',
  }) {
    if (queryTokens.isEmpty && rawQueryLower.isEmpty) return 0;
    double score = 0;
    for (final field in targetFields) {
      final fLower = field.trim().toLowerCase();
      if (fLower.isEmpty) continue;
      if (rawQueryLower.isNotEmpty &&
          fLower.length >= 3 &&
          rawQueryLower.contains(fLower)) {
        score += 5;
      }
      final fieldTokens = tokenize(fLower);
      if (fieldTokens.isEmpty) continue;
      for (final q in queryTokens) {
        if (fieldTokens.contains(q)) {
          score += 3;
        } else if (q.length >= 4 &&
            fieldTokens.any((ft) => ft.startsWith(q) || q.startsWith(ft))) {
          score += 1.5;
        }
      }
    }
    return score;
  }

  /// Infers likely native tool category keys from natural language [query].
  static Set<String> inferToolCategories(String query) {
    final lower = query.toLowerCase();
    final tokens = tokenize(query);
    if (tokens.isEmpty && lower.trim().isEmpty) return const <String>{};
    final matched = <String>{};
    for (final entry in _categoryKeywords.entries) {
      for (final kw in entry.value) {
        if (tokens.contains(kw) ||
            (kw.contains('-') && lower.contains(kw))) {
          matched.add(entry.key);
          break;
        }
      }
    }
    return matched;
  }

  /// Infers eligible MCP server slugs whose names, slugs, tools, or descriptions
  /// match [query].
  static Set<String> inferMcpServerSlugs(
    String query,
    List<ResolvedMcpToolTarget> eligibleTools,
  ) {
    if (eligibleTools.isEmpty) return const <String>{};
    final lower = query.toLowerCase();
    final tokens = tokenize(query);
    if (tokens.isEmpty) return const <String>{};

    final scoreBySlug = <String, double>{};
    final seenServers = <String>{};
    for (final target in eligibleTools) {
      final slug = target.server.slug;
      double s = scoreTextOverlap(
        tokens,
        [target.tool.name.replaceAll('_', ' '), target.tool.description],
        rawQueryLower: lower,
      );
      if (seenServers.add(slug)) {
        s += scoreTextOverlap(
          tokens,
          [target.server.name, target.server.slug.replaceAll('_', ' ')],
          rawQueryLower: lower,
        );
      }
      if (s > 0) {
        scoreBySlug[slug] = (scoreBySlug[slug] ?? 0) + s;
      }
    }
    return scoreBySlug.entries
        .where((e) => e.value >= 1.5)
        .map((e) => e.key)
        .toSet();
  }

  /// Builds a concise single-line skill fingerprint for Stage 1 selection / triage.
  static String skillFingerprint(CustomSkill skill) {
    final kw = skill.triggerKeywords.take(4).join(', ');
    final kwPart = kw.isNotEmpty ? ' [$kw]' : '';
    final disabledTag = skill.isEnabled ? '' : ' (disabled)';
    return '${skill.id} | ${skill.name} (${skill.category})$disabledTag$kwPart';
  }

  /// Builds a concise single-line persona fingerprint for Stage 1 selection.
  static String personaFingerprint(AgentPersona persona) {
    final desc = _truncate(persona.description, 80);
    return '${persona.id} | ${persona.name}: $desc';
  }

  /// Builds a concise single-line MCP server capability fingerprint from
  /// [server] and its eligible [tools].
  static String mcpServerFingerprint(
    McpServerConfig server,
    List<McpToolDescriptor> tools,
  ) {
    final previewNames = tools.take(6).map((t) => t.name).join(', ');
    final extra = tools.length > 6 ? ' (+${tools.length - 6} more)' : '';
    final descTokens = <String>{};
    for (final t in tools.take(10)) {
      descTokens.addAll(tokenize('${t.name} ${t.description}').take(4));
      if (descTokens.length >= 10) break;
    }
    final kwPart = descTokens.isNotEmpty
        ? ' [keys: ${descTokens.take(8).join(', ')}]'
        : '';
    return '${server.slug} (${server.name}, ${tools.length} tools): $previewNames$extra$kwPart';
  }

  /// Returns whether a catalog exceeds adaptive 2-stage LLM selection thresholds.
  static bool shouldUseTwoStageCatalog({
    required int skillCount,
    required int mcpToolCount,
    required int estimatedCatalogChars,
  }) {
    return skillCount > largeSkillCatalogThreshold ||
        mcpToolCount > largeMcpToolThreshold ||
        estimatedCatalogChars > largeCatalogCharThreshold;
  }

  /// Ranks and splits [skills] into top-K full entries and remaining compact entries.
  static ScoredCatalogSlice<CustomSkill> selectRelevantSkills(
    String query,
    List<CustomSkill> skills, {
    int maxFull = composerTopSkills,
    Set<String> forceIncludeIds = const <String>{},
  }) {
    if (skills.length <= maxFull) {
      return ScoredCatalogSlice(top: List.of(skills), rest: const []);
    }
    final lower = query.toLowerCase();
    final tokens = tokenize(query);
    final scored = skills.map((s) {
      double score = forceIncludeIds.contains(s.id) ? 1000 : 0;
      score += scoreTextOverlap(
        tokens,
        [s.name, s.category, s.description, ...s.triggerKeywords],
        rawQueryLower: lower,
      );
      if (!s.isSystemTemplate) score += 0.5;
      if (!s.isEnabled) score -= 0.5;
      return _ScoredItem(s, score);
    }).toList()
      ..sort((a, b) => b.score.compareTo(a.score));

    final top = scored.take(maxFull).map((e) => e.item).toList();
    final rest = scored.skip(maxFull).map((e) => e.item).toList();
    return ScoredCatalogSlice(top: top, rest: rest);
  }

  /// Ranks and splits [personas] into top-K full entries and remaining entries.
  static ScoredCatalogSlice<AgentPersona> selectRelevantPersonas(
    String query,
    List<AgentPersona> personas, {
    int maxFull = composerTopPersonas,
    Set<String> forceIncludeIds = const <String>{},
  }) {
    if (personas.length <= maxFull) {
      return ScoredCatalogSlice(top: List.of(personas), rest: const []);
    }
    final lower = query.toLowerCase();
    final tokens = tokenize(query);
    final scored = personas.map((p) {
      double score = forceIncludeIds.contains(p.id) ? 1000 : 0;
      if (p.isDefault) score += 0.25;
      score += scoreTextOverlap(
        tokens,
        [p.name, p.description],
        rawQueryLower: lower,
      );
      return _ScoredItem(p, score);
    }).toList()
      ..sort((a, b) => b.score.compareTo(a.score));

    return ScoredCatalogSlice(
      top: scored.take(maxFull).map((e) => e.item).toList(),
      rest: scored.skip(maxFull).map((e) => e.item).toList(),
    );
  }

  /// Ranks and selects the top-K relevant MCP tools for [query].
  static List<ResolvedMcpToolTarget> selectRelevantMcpTools(
    String query,
    List<ResolvedMcpToolTarget> tools, {
    int maxTools = composerTopMcpTools,
    Set<String> forceIncludeSlugs = const <String>{},
    Set<String> forceIncludeNames = const <String>{},
  }) {
    if (tools.length <= maxTools) return List.of(tools);
    final lower = query.toLowerCase();
    final tokens = tokenize(query);
    final scored = tools.map((t) {
      double score = 0;
      if (forceIncludeNames.contains(t.exposedName) ||
          forceIncludeNames.contains(t.tool.name)) {
        score += 1000;
      } else if (forceIncludeSlugs.contains(t.server.slug)) {
        score += 50;
      }
      score += scoreTextOverlap(
        tokens,
        [
          t.server.name,
          t.server.slug.replaceAll('_', ' '),
          t.tool.name.replaceAll('_', ' '),
          t.tool.description,
        ],
        rawQueryLower: lower,
      );
      return _ScoredItem(t, score);
    }).toList()
      ..sort((a, b) => b.score.compareTo(a.score));

    return scored.take(maxTools).map((e) => e.item).toList();
  }

  /// Builds a deterministic Tier-0 [TaskToolScope] for a task or recipe.
  ///
  /// When an [activeRecipe] has expanded steps, only the categories and MCP
  /// servers referenced by those steps are hydrated initially (with
  /// `allowRequestToolsEscapeHatch: true` so the agent can unlock more if needed).
  static TaskToolScope buildTier0TaskScope({
    required String goal,
    required List<ResolvedMcpToolTarget> eligibleMcpTools,
    CustomSkill? activeRecipe,
    Iterable<String> recipeActionHints = const [],
    String personaMcpGuidance = '',
  }) {
    if (activeRecipe != null) {
      final hints = recipeActionHints.toList();
      final categories = categoriesForActionHints(hints);
      final recipeMcpSlugs = <String>{};
      final recipeMentionsMcpMeta = hints.any(McpServerService.isMetaTool);
      for (final hint in hints) {
        if (hint.startsWith('mcp__')) {
          final without = hint.substring(5);
          final sep = without.indexOf('__');
          if (sep > 0) recipeMcpSlugs.add(without.substring(0, sep));
        }
      }
      if (recipeMentionsMcpMeta || recipeMcpSlugs.isNotEmpty) {
        return TaskToolScope(
          allowedCategoryKeys: categories,
          allowedMcpServerSlugs: recipeMcpSlugs.isNotEmpty ? recipeMcpSlugs : null,
          includeNativeTools: categories.isNotEmpty,
          includeMcpTools: true,
          allowRequestToolsEscapeHatch: true,
        );
      }
      final inferredMcp = inferMcpServerSlugs(goal, eligibleMcpTools);
      final hasMcpMatch = inferredMcp.isNotEmpty;
      return TaskToolScope(
        allowedCategoryKeys: categories,
        allowedMcpServerSlugs: hasMcpMatch ? inferredMcp : const <String>{},
        includeNativeTools: categories.isNotEmpty,
        includeMcpTools: hasMcpMatch,
        allowRequestToolsEscapeHatch: true,
      );
    }

    final inferredCats = inferToolCategories(goal);
    final inferredMcp = inferMcpServerSlugs(
      '$goal $personaMcpGuidance',
      eligibleMcpTools,
    );
    final isLargeMcp = eligibleMcpTools.length > largeMcpToolThreshold;

    // Small MCP set: keep all eligible MCPs visible when none match explicitly
    // so zero-overlap semantic queries (e.g. "AAPL" -> yahoo_finance) still work.
    if (!isLargeMcp) {
      return TaskToolScope(
        allowedCategoryKeys: inferredCats.isNotEmpty ? inferredCats : null,
        allowedMcpServerSlugs: inferredMcp.isNotEmpty ? inferredMcp : null,
        includeNativeTools: true,
        includeMcpTools: eligibleMcpTools.isNotEmpty,
        allowRequestToolsEscapeHatch: true,
      );
    }

    return TaskToolScope(
      allowedCategoryKeys: inferredCats.isNotEmpty ? inferredCats : null,
      allowedMcpServerSlugs:
          inferredMcp.isNotEmpty ? inferredMcp : const <String>{},
      includeNativeTools: true,
      includeMcpTools: eligibleMcpTools.isNotEmpty,
      compactMcpIndexOnly: inferredMcp.isEmpty,
      allowRequestToolsEscapeHatch: true,
    );
  }

  /// Parses `request_tools` action parameters into normalized category keys and
  /// MCP server slugs (accepting either server slug or server ID).
  static ({
    Set<String> categories,
    Set<String> mcpServerSlugs,
    bool includeAllNative,
    bool includeAllMcp,
  }) parseRequestToolsParams(
    Map<String, dynamic> params, {
    Iterable<McpServerConfig> knownServers = const [],
  }) {
    final rawCats = _asStringList(params['categories'] ?? params['category']);
    final rawServers = _asStringList(
      params['mcp_servers'] ?? params['servers'] ?? params['server'],
    );
    final allNative = params['all_native'] == true ||
        rawCats.any((c) => c.toLowerCase() == 'all');
    final allMcp = params['all_mcp'] == true ||
        rawServers.any((s) => s.toLowerCase() == 'all');

    final categories = <String>{};
    for (final c in rawCats) {
      final norm = normalizeCategoryKey(c);
      if (norm != null) categories.add(norm);
    }

    final idToSlug = {for (final s in knownServers) s.id.toLowerCase(): s.slug};
    final slugs = <String>{};
    for (final raw in rawServers) {
      final lower = raw.trim().toLowerCase();
      if (lower.isEmpty || lower == 'all') continue;
      slugs.add(idToSlug[lower] ?? lower);
    }

    return (
      categories: categories,
      mcpServerSlugs: slugs,
      includeAllNative: allNative,
      includeAllMcp: allMcp,
    );
  }

  static List<String> _asStringList(dynamic raw) {
    if (raw == null) return const [];
    if (raw is List) {
      return raw
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    if (raw is String) {
      return raw
          .split(',')
          .map((e) => e.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    return [raw.toString().trim()];
  }

  static String _truncate(String text, int maxChars) {
    final clean = text.trim();
    if (clean.length <= maxChars) return clean;
    return '${clean.substring(0, maxChars)}...';
  }
}
