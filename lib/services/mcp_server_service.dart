import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/agent_persona.dart';
import '../models/agent_tool.dart';
import '../models/mcp_server.dart';
import 'mcp_auth_provider.dart';
import 'mcp_client_service.dart';
import 'prompt_context_optimizer.dart';

class ResolvedMcpToolTarget {
  final McpServerConfig server;
  final McpToolDescriptor tool;
  final String exposedName;

  const ResolvedMcpToolTarget({
    required this.server,
    required this.tool,
    required this.exposedName,
  });
}

class McpServerRefreshResult {
  final bool success;
  final McpServerConfig? server;
  final McpCapabilitiesDiscovery? discovery;
  final String? errorMessage;
  final McpErrorKind? errorKind;

  const McpServerRefreshResult({
    required this.success,
    this.server,
    this.discovery,
    this.errorMessage,
    this.errorKind,
  });
}

/// Manages global MCP switches, persisted server configurations (`mcp_servers.json`),
/// isolated secret credentials (`mcp_secrets.json`), deterministic tool naming,
/// persona scoping, and active cancellation hooks across UI, runtime, and overlay isolates.
class McpServerService {
  static final McpServerService _instance = McpServerService._internal();
  factory McpServerService() => _instance;
  McpServerService._internal() {
    McpSecretRedactor.registerSecretsProvider(allSecretValues);
  }

  static const String prefMcpEnabled = 'mcp_enabled';
  static const String prefMcpAllowBackground = 'mcp_allow_background';
  static const String prefMcpPromptToolCap = 'mcp_prompt_tool_cap';

  static const bool defaultMcpEnabled = false;
  static const bool defaultAllowBackground = false;
  static const int minPromptToolCap = 5;
  static const int maxPromptToolCap = 50;
  static const int defaultPromptToolCap = 20;

  static const String mcpListResourcesTool = 'mcp_list_resources';
  static const String mcpReadResourceTool = 'mcp_read_resource';
  static const String mcpListPromptsTool = 'mcp_list_prompts';
  static const String mcpGetPromptTool = 'mcp_get_prompt';

  static const Set<String> metaToolNames = {
    mcpListResourcesTool,
    mcpReadResourceTool,
    mcpListPromptsTool,
    mcpGetPromptTool,
  };

  bool _mcpEnabled = defaultMcpEnabled;
  bool _allowBackground = defaultAllowBackground;
  int _promptToolCap = defaultPromptToolCap;

  List<McpServerConfig> _servers = [];
  Map<String, McpServerSecrets> _secretsByServerId = {};

  final Map<String, ({String serverId, String rawToolName})> _exposedToTarget =
      {};
  final Map<String, String> _targetToExposed = {};
  final Map<String, String> _serverFingerprintCache = {};
  final Map<String, Set<McpCancelToken>> _activeTokensByServer = {};

  bool _initialized = false;
  bool _skipDiskIoForTest = false;
  Future<Directory> Function()? _directoryProviderForTest;

  final ValueNotifier<int> settingsChangedNotifier = ValueNotifier<int>(0);

  bool get mcpEnabled => _mcpEnabled;
  bool get allowMcpInBackground => _allowBackground;
  int get promptToolCap => _promptToolCap;
  List<McpServerConfig> get servers => List.unmodifiable(_servers);

  McpAuthProvider createAuthProvider() => StaticMcpAuthProvider(getSecrets);

  static bool isMetaTool(String rawAction) =>
      metaToolNames.contains(rawAction.trim());

  static bool isMcpToolAction(String rawAction) {
    final trimmed = rawAction.trim();
    return trimmed.startsWith('mcp__') || metaToolNames.contains(trimmed);
  }

  bool isRegisteredDynamicTool(String rawAction) => isMcpToolAction(rawAction);

  McpServerConfig? getById(String id) {
    for (final s in _servers) {
      if (s.id == id) return s;
    }
    return null;
  }

  McpServerConfig? getBySlug(String slug) {
    final norm = slug.trim();
    for (final s in _servers) {
      if (s.slug == norm) return s;
    }
    return null;
  }

  Future<McpServerSecrets> getSecrets(String serverId) async {
    await init();
    return _secretsByServerId[serverId] ?? const McpServerSecrets();
  }

  McpServerSecrets getSecretsSync(String serverId) {
    return _secretsByServerId[serverId] ?? const McpServerSecrets();
  }

  bool hasStoredSecrets(String serverId) {
    final sec = _secretsByServerId[serverId];
    return sec != null && !sec.isEmpty;
  }

  Iterable<String> allSecretValues() sync* {
    for (final entry in _secretsByServerId.entries) {
      final sec = entry.value;
      if (sec.bearerToken != null && sec.bearerToken!.isNotEmpty) {
        yield sec.bearerToken!;
      }
      if (sec.basicUsername != null && sec.basicUsername!.isNotEmpty) {
        yield sec.basicUsername!;
      }
      if (sec.basicPassword != null && sec.basicPassword!.isNotEmpty) {
        yield sec.basicPassword!;
      }
      if ((sec.basicUsername ?? '').isNotEmpty ||
          (sec.basicPassword ?? '').isNotEmpty) {
        final rawBasic = '${sec.basicUsername ?? ''}:${sec.basicPassword ?? ''}';
        yield base64Encode(utf8.encode(rawBasic));
      }
      if (sec.apiKey != null && sec.apiKey!.isNotEmpty) {
        yield sec.apiKey!;
      }
      for (final v in sec.customHeaders.values) {
        if (v.isNotEmpty) yield v;
      }
    }
  }

  @visibleForTesting
  void configureForTest({
    bool mcpEnabled = defaultMcpEnabled,
    bool allowBackground = defaultAllowBackground,
    int promptToolCap = defaultPromptToolCap,
    List<McpServerConfig> initialServers = const [],
    Map<String, McpServerSecrets> initialSecrets = const {},
    Future<Directory> Function()? directoryProvider,
    bool skipDiskIo = true,
    bool initialized = true,
  }) {
    _mcpEnabled = mcpEnabled;
    _allowBackground = allowBackground;
    _promptToolCap = promptToolCap.clamp(minPromptToolCap, maxPromptToolCap);
    _servers = List<McpServerConfig>.from(initialServers);
    _secretsByServerId = Map<String, McpServerSecrets>.from(initialSecrets);
    _directoryProviderForTest = directoryProvider;
    _skipDiskIoForTest = skipDiskIo;
    _initialized = initialized;
    _activeTokensByServer.clear();
    _rebuildToolMapping();
    McpSecretRedactor.registerSecretsProvider(allSecretValues);
    settingsChangedNotifier.value++;
  }

  Future<Directory> resolveDataDirectory() async {
    if (_directoryProviderForTest != null) {
      return await _directoryProviderForTest!();
    }
    return await getApplicationDocumentsDirectory();
  }

  Future<void> init({bool forceReload = false}) async {
    if (_skipDiskIoForTest) {
      _initialized = true;
      return;
    }
    if (_initialized && !forceReload) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      if (forceReload) {
        await prefs.reload();
      }
      _mcpEnabled = prefs.getBool(prefMcpEnabled) ?? defaultMcpEnabled;
      _allowBackground =
          prefs.getBool(prefMcpAllowBackground) ?? defaultAllowBackground;
      final rawCap = prefs.getInt(prefMcpPromptToolCap);
      _promptToolCap = rawCap != null
          ? rawCap.clamp(minPromptToolCap, maxPromptToolCap)
          : defaultPromptToolCap;
    } catch (_) {}

    await _loadFromDisk();
    _rebuildToolMapping();
    _initialized = true;
  }

  Future<void> _loadFromDisk() async {
    try {
      final dir = await resolveDataDirectory();
      final serversFile = File('${dir.path}/mcp_servers.json');
      if (await serversFile.exists()) {
        final raw = await serversFile.readAsString();
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map && decoded['servers'] is List) {
            _servers = (decoded['servers'] as List)
                .whereType<Map>()
                .map(
                  (e) => McpServerConfig.fromJson(Map<String, dynamic>.from(e)),
                )
                .where((s) => s.id.isNotEmpty)
                .toList();
          } else {
            _servers = [];
          }
        } catch (_) {
          await _quarantineCorruptFile(serversFile);
          _servers = [];
        }
      } else {
        _servers = [];
      }

      final secretsFile = File('${dir.path}/mcp_secrets.json');
      if (await secretsFile.exists()) {
        final raw = await secretsFile.readAsString();
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map && decoded['secrets'] is Map) {
            final map = decoded['secrets'] as Map;
            final loaded = <String, McpServerSecrets>{};
            for (final entry in map.entries) {
              if (entry.value is Map) {
                loaded[entry.key.toString()] = McpServerSecrets.fromJson(
                  Map<String, dynamic>.from(entry.value as Map),
                );
              }
            }
            _secretsByServerId = loaded;
          } else {
            _secretsByServerId = {};
          }
        } catch (_) {
          await _quarantineCorruptFile(secretsFile);
          _secretsByServerId = {};
        }
      } else {
        _secretsByServerId = {};
      }
    } catch (_) {
      _servers = [];
      _secretsByServerId = {};
    }
  }

  Future<void> _quarantineCorruptFile(File file) async {
    try {
      final backup = File(
        '${file.path}.corrupt.${DateTime.now().millisecondsSinceEpoch}',
      );
      await file.rename(backup.path);
    } catch (_) {}
  }

  Future<void> _persistServers() async {
    if (_skipDiskIoForTest) return;
    final dir = await resolveDataDirectory();
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final target = File('${dir.path}/mcp_servers.json');
    final tmp = File('${dir.path}/mcp_servers.json.tmp');
    final payload = jsonEncode({
      'schema_version': 1,
      'servers': _servers.map((s) => s.toJson()).toList(),
    });
    await tmp.writeAsString(payload, flush: true);
    await tmp.rename(target.path);
  }

  Future<void> _persistSecrets() async {
    if (_skipDiskIoForTest) return;
    final dir = await resolveDataDirectory();
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final target = File('${dir.path}/mcp_secrets.json');
    final tmp = File('${dir.path}/mcp_secrets.json.tmp');
    final encodedSecrets = <String, dynamic>{};
    for (final entry in _secretsByServerId.entries) {
      if (!entry.value.isEmpty) {
        encodedSecrets[entry.key] = entry.value.toJson();
      }
    }
    final payload = jsonEncode({
      'schema_version': 1,
      'secrets': encodedSecrets,
    });
    await tmp.writeAsString(payload, flush: true);
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', tmp.path]);
      } catch (_) {}
    }
    await tmp.rename(target.path);
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', target.path]);
      } catch (_) {}
    }
  }

  Future<void> setMcpEnabled(bool enabled) async {
    await init();
    _mcpEnabled = enabled;
    if (!enabled) {
      for (final id in _activeTokensByServer.keys.toList()) {
        _cancelTokensForServer(id, 'MCP disabled globally');
      }
    }
    if (!_skipDiskIoForTest) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(prefMcpEnabled, enabled);
      } catch (_) {}
    }
    settingsChangedNotifier.value++;
  }

  Future<void> setAllowMcpInBackground(bool allow) async {
    await init();
    _allowBackground = allow;
    if (!_skipDiskIoForTest) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(prefMcpAllowBackground, allow);
      } catch (_) {}
    }
    settingsChangedNotifier.value++;
  }

  Future<void> setPromptToolCap(int cap) async {
    await init();
    _promptToolCap = cap.clamp(minPromptToolCap, maxPromptToolCap);
    if (!_skipDiskIoForTest) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(prefMcpPromptToolCap, _promptToolCap);
      } catch (_) {}
    }
    settingsChangedNotifier.value++;
  }

  String generateNewId() {
    final rng = Random.secure();
    final bytes = List<int>.generate(8, (_) => rng.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'mcp_${DateTime.now().millisecondsSinceEpoch}_$hex';
  }

  String deriveUniqueSlug(String name, {String? excludeServerId}) {
    var base = name
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (base.isEmpty) base = 'mcp_server';
    if (base.length > 24) {
      base = base.substring(0, 24).replaceAll(RegExp(r'_+$'), '');
      if (base.isEmpty) base = 'mcp';
    }

    final existingSlugs = _servers
        .where((s) => s.id != excludeServerId)
        .map((s) => s.slug)
        .toSet();
    if (!existingSlugs.contains(base)) return base;

    var counter = 2;
    while (true) {
      final suffix = '_$counter';
      final maxBaseLen = 24 - suffix.length;
      final prefix =
          base.length > maxBaseLen ? base.substring(0, maxBaseLen) : base;
      final candidate = '$prefix$suffix';
      if (!existingSlugs.contains(candidate)) return candidate;
      counter++;
    }
  }

  Future<McpServerConfig> upsertServer(
    McpServerConfig config, {
    McpServerSecrets? newSecrets,
    bool replaceSecrets = false,
  }) async {
    await init();
    final existingIdx = _servers.indexWhere((s) => s.id == config.id);
    final isNew = existingIdx < 0;

    final resolvedId =
        config.id.trim().isEmpty ? generateNewId() : config.id.trim();
    // Slug is immutable after creation so existing CustomSkill / persona refs stay valid.
    final resolvedSlug = isNew
        ? (config.slug.trim().isNotEmpty
            ? deriveUniqueSlug(config.slug)
            : deriveUniqueSlug(config.name))
        : _servers[existingIdx].slug;

    final savedConfig = config.copyWith(
      id: resolvedId,
      slug: resolvedSlug,
    );

    if (isNew) {
      _servers.add(savedConfig);
    } else {
      final previous = _servers[existingIdx];
      _servers[existingIdx] = savedConfig;
      if (!savedConfig.isEnabled ||
          previous.url != savedConfig.url ||
          previous.authType != savedConfig.authType) {
        _cancelTokensForServer(
          resolvedId,
          'MCP server configuration changed or disabled',
        );
      }
      if (previous.authType != savedConfig.authType && !replaceSecrets) {
        _secretsByServerId.remove(resolvedId);
      }
    }

    if (savedConfig.authType == McpAuthType.none) {
      _secretsByServerId.remove(resolvedId);
    } else if (replaceSecrets) {
      if (newSecrets == null || newSecrets.isEmpty) {
        _secretsByServerId.remove(resolvedId);
      } else {
        _secretsByServerId[resolvedId] = newSecrets;
      }
    } else if (newSecrets != null && !newSecrets.isEmpty) {
      _secretsByServerId[resolvedId] = newSecrets;
    }

    _rebuildToolMapping();
    await _persistServers();
    await _persistSecrets();
    settingsChangedNotifier.value++;
    return savedConfig;
  }

  Future<void> setServerEnabled(String serverId, bool enabled) async {
    await init();
    final idx = _servers.indexWhere((s) => s.id == serverId);
    if (idx < 0) return;
    _servers[idx] = _servers[idx].copyWith(isEnabled: enabled);
    if (!enabled) {
      _cancelTokensForServer(serverId, 'MCP server disabled');
    }
    _rebuildToolMapping();
    await _persistServers();
    settingsChangedNotifier.value++;
  }

  Future<void> deleteServer(String serverId) async {
    await init();
    _cancelTokensForServer(serverId, 'MCP server deleted');
    _servers.removeWhere((s) => s.id == serverId);
    _secretsByServerId.remove(serverId);
    _rebuildToolMapping();
    await _persistServers();
    await _persistSecrets();
    settingsChangedNotifier.value++;
  }

  Future<McpServerConfig?> updateServerCapabilities(
    String serverId,
    McpCapabilitiesDiscovery discovery,
  ) async {
    await init();
    final idx = _servers.indexWhere((s) => s.id == serverId);
    if (idx < 0) return null;
    final current = _servers[idx];
    final updated = current.copyWith(
      cachedTools: discovery.tools,
      cachedResources: discovery.resources,
      cachedResourceTemplates: discovery.resourceTemplates,
      cachedPrompts: discovery.prompts,
      lastConnectedAt: DateTime.now(),
      clearLastConnectionError: true,
      clearLastErrorKind: true,
    );
    _servers[idx] = updated;
    _rebuildToolMapping();
    await _persistServers();
    settingsChangedNotifier.value++;
    return updated;
  }

  Future<void> recordServerError(
    String serverId, {
    required String message,
    required McpErrorKind kind,
  }) async {
    await init();
    final idx = _servers.indexWhere((s) => s.id == serverId);
    if (idx < 0) return;
    // Preserve cachedTools / cachedResources / cachedPrompts on failed refresh.
    _servers[idx] = _servers[idx].copyWith(
      lastConnectionError: McpSecretRedactor.scrubText(message),
      lastErrorKind: kind,
    );
    await _persistServers();
    settingsChangedNotifier.value++;
  }

  Future<McpServerRefreshResult> refreshServer(
    String serverId, {
    McpClientService? client,
  }) async {
    await init();
    final server = getById(serverId);
    if (server == null) {
      return const McpServerRefreshResult(
        success: false,
        errorMessage: 'Server not found.',
        errorKind: McpErrorKind.protocolError,
      );
    }
    final activeClient = client ?? McpClientService(authProvider: createAuthProvider());
    try {
      final discovery = await activeClient.refreshCapabilities(server);
      final updated = await updateServerCapabilities(serverId, discovery);
      return McpServerRefreshResult(
        success: true,
        server: updated ?? server,
        discovery: discovery,
      );
    } on McpClientException catch (e) {
      final scrubbed = McpSecretRedactor.scrubText(e.message);
      await recordServerError(serverId, message: scrubbed, kind: e.kind);
      return McpServerRefreshResult(
        success: false,
        server: getById(serverId),
        errorMessage: scrubbed,
        errorKind: e.kind,
      );
    } catch (e) {
      final scrubbed = McpSecretRedactor.scrubText(e.toString());
      await recordServerError(
        serverId,
        message: scrubbed,
        kind: McpErrorKind.unreachable,
      );
      return McpServerRefreshResult(
        success: false,
        server: getById(serverId),
        errorMessage: scrubbed,
        errorKind: McpErrorKind.unreachable,
      );
    }
  }

  /// Tests a transient unsaved/draft server config & secret set without persisting it.
  Future<McpServerRefreshResult> testConnectionDraft(
    McpServerConfig draftConfig, {
    McpServerSecrets? draftSecrets,
    bool useStoredSecretsIfEmpty = false,
    McpClientService? client,
  }) async {
    await init();
    final effectiveSecrets =
        (draftSecrets != null && !draftSecrets.isEmpty)
            ? draftSecrets
            : (useStoredSecretsIfEmpty
                ? getSecretsSync(draftConfig.id)
                : const McpServerSecrets());
    final authProvider = StaticMcpAuthProvider((serverId) async {
      if (serverId == draftConfig.id) return effectiveSecrets;
      return getSecrets(serverId);
    });
    final activeClient = client ?? McpClientService(authProvider: authProvider);
    try {
      final discovery = await activeClient.refreshCapabilities(draftConfig);
      return McpServerRefreshResult(
        success: true,
        server: draftConfig.copyWith(
          cachedTools: discovery.tools,
          cachedResources: discovery.resources,
          cachedResourceTemplates: discovery.resourceTemplates,
          cachedPrompts: discovery.prompts,
          lastConnectedAt: DateTime.now(),
          clearLastConnectionError: true,
          clearLastErrorKind: true,
        ),
        discovery: discovery,
      );
    } on McpClientException catch (e) {
      return McpServerRefreshResult(
        success: false,
        errorMessage: McpSecretRedactor.scrubText(e.message),
        errorKind: e.kind,
      );
    } catch (e) {
      return McpServerRefreshResult(
        success: false,
        errorMessage: McpSecretRedactor.scrubText(e.toString()),
        errorKind: McpErrorKind.unreachable,
      );
    }
  }

  Future<McpServerConfig?> updateToolOverrides(
    String serverId,
    String rawToolName, {
    bool? isEnabled,
    McpInteractivePolicy? interactivePolicy,
    bool clearInteractivePolicy = false,
    bool? allowInBackground,
    bool clearAllowInBackground = false,
  }) async {
    await init();
    final idx = _servers.indexWhere((s) => s.id == serverId);
    if (idx < 0) return null;
    final current = _servers[idx];

    final disabled = Set<String>.from(current.disabledToolNames);
    if (isEnabled != null) {
      if (isEnabled) {
        disabled.remove(rawToolName);
      } else {
        disabled.add(rawToolName);
      }
    }

    final policies =
        Map<String, McpInteractivePolicy>.from(current.perToolPolicies);
    if (clearInteractivePolicy) {
      policies.remove(rawToolName);
    } else if (interactivePolicy != null) {
      policies[rawToolName] = interactivePolicy;
    }

    final bgMap = Map<String, bool>.from(current.perToolAllowInBackground);
    if (clearAllowInBackground) {
      bgMap.remove(rawToolName);
    } else if (allowInBackground != null) {
      bgMap[rawToolName] = allowInBackground;
    }

    final updated = current.copyWith(
      disabledToolNames: disabled,
      perToolPolicies: policies,
      perToolAllowInBackground: bgMap,
    );
    _servers[idx] = updated;
    _rebuildToolMapping();
    await _persistServers();
    settingsChangedNotifier.value++;
    return updated;
  }

  void registerActiveCancelToken(String serverId, McpCancelToken token) {
    final set = _activeTokensByServer.putIfAbsent(serverId, () => {});
    set.add(token);
  }

  void unregisterActiveCancelToken(String serverId, McpCancelToken token) {
    final set = _activeTokensByServer[serverId];
    if (set == null) return;
    set.remove(token);
    if (set.isEmpty) {
      _activeTokensByServer.remove(serverId);
    }
  }

  void _cancelTokensForServer(String serverId, String reason) {
    final tokens = _activeTokensByServer.remove(serverId);
    if (tokens == null) return;
    for (final token in tokens) {
      token.cancel(reason);
    }
  }

  static String _fnv1aHex6(String input) {
    var hash = 0x811c9dc5;
    for (final codeUnit in utf8.encode(input)) {
      hash ^= codeUnit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0').substring(0, 6);
  }

  static String sanitizeExposedToolName(
    String serverSlug,
    String rawToolName, {
    Set<String> alreadyUsed = const {},
  }) {
    final prefix = 'mcp__${serverSlug}__';
    var sanitized = rawToolName.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    if (sanitized.isEmpty) sanitized = 'tool';

    var candidate = '$prefix$sanitized';
    if (candidate.length <= 64 && !alreadyUsed.contains(candidate)) {
      return candidate;
    }

    final hash = _fnv1aHex6('$serverSlug:$rawToolName');
    final suffix = '_$hash';
    final maxRawLen = (64 - prefix.length - suffix.length).clamp(1, 64);
    final trimmedRaw =
        sanitized.length > maxRawLen ? sanitized.substring(0, maxRawLen) : sanitized;
    candidate = '$prefix$trimmedRaw$suffix';
    if (!alreadyUsed.contains(candidate)) {
      return candidate;
    }

    var idx = 2;
    while (true) {
      final extra = '_$idx';
      final maxLen = (64 - prefix.length - suffix.length - extra.length).clamp(1, 64);
      final base =
          sanitized.length > maxLen ? sanitized.substring(0, maxLen) : sanitized;
      final next = '$prefix$base$suffix$extra';
      if (!alreadyUsed.contains(next)) return next;
      idx++;
    }
  }

  void _rebuildToolMapping() {
    _exposedToTarget.clear();
    _targetToExposed.clear();
    _serverFingerprintCache.clear();

    for (final server in _servers) {
      final usedInServer = <String>{};
      for (final tool in server.cachedTools) {
        final exposed = sanitizeExposedToolName(
          server.slug,
          tool.name,
          alreadyUsed: usedInServer,
        );
        usedInServer.add(exposed);
        _exposedToTarget[exposed] = (
          serverId: server.id,
          rawToolName: tool.name,
        );
        _targetToExposed['${server.id}\n${tool.name}'] = exposed;
      }
      final enabledTools = server.cachedTools
          .where((t) => !server.disabledToolNames.contains(t.name))
          .toList(growable: false);
      _serverFingerprintCache[server.id] =
          PromptContextOptimizer.mcpServerFingerprint(server, enabledTools);
    }
  }

  /// Returns a cached one-line capability fingerprint for [server].
  /// When [persona] and [origin] are provided, scopes the fingerprint strictly
  /// to eligible tools for that context.
  String getServerCapabilityFingerprint(
    McpServerConfig server, {
    AgentPersona? persona,
    TaskOriginContext? origin,
  }) {
    if (persona == null && origin == null) {
      return _serverFingerprintCache[server.id] ??
          PromptContextOptimizer.mcpServerFingerprint(
            server,
            server.cachedTools
                .where((t) => !server.disabledToolNames.contains(t.name))
                .toList(growable: false),
          );
    }
    final effOrigin = origin ?? TaskOriginContext.homeChat();
    final filtered = eligibleTools(persona: persona, origin: effOrigin)
        .where((t) => t.server.id == server.id)
        .map((t) => t.tool)
        .toList(growable: false);
    if (filtered.isEmpty) return '';
    return PromptContextOptimizer.mcpServerFingerprint(server, filtered);
  }

  String exposedNameFor(McpServerConfig server, String rawToolName) {
    return _targetToExposed['${server.id}\n$rawToolName'] ??
        sanitizeExposedToolName(server.slug, rawToolName);
  }

  ResolvedMcpToolTarget? resolveToolTarget(String rawAction) {
    final trimmed = rawAction.trim();
    if (!trimmed.startsWith('mcp__')) return null;

    final indexed = _exposedToTarget[trimmed];
    if (indexed != null) {
      final server = getById(indexed.serverId);
      if (server != null) {
        for (final tool in server.cachedTools) {
          if (tool.name == indexed.rawToolName) {
            return ResolvedMcpToolTarget(
              server: server,
              tool: tool,
              exposedName: trimmed,
            );
          }
        }
      }
    }

    // Fallback: parse mcp__<slug>__<rawName> directly for uncached/imported steps.
    final withoutPrefix = trimmed.substring(5);
    final sepIdx = withoutPrefix.indexOf('__');
    if (sepIdx <= 0) return null;
    final slug = withoutPrefix.substring(0, sepIdx);
    final toolPart = withoutPrefix.substring(sepIdx + 2);
    if (toolPart.isEmpty) return null;

    final server = getBySlug(slug);
    if (server == null) return null;
    for (final tool in server.cachedTools) {
      if (tool.name == toolPart ||
          exposedNameFor(server, tool.name) == trimmed) {
        return ResolvedMcpToolTarget(
          server: server,
          tool: tool,
          exposedName: exposedNameFor(server, tool.name),
        );
      }
    }
    return null;
  }

  bool isServerEligibleForPersona(
    McpServerConfig server, {
    AgentPersona? persona,
    required TaskOriginContext origin,
  }) {
    if (!_mcpEnabled) return false;
    if (!server.isEnabled) return false;
    if (origin.channel == TaskOriginChannel.routineAutomated &&
        !_allowBackground) {
      return false;
    }

    if (persona == null) {
      return server.exposeGlobally;
    }

    switch (persona.mcpScopeMode) {
      case McpPersonaScopeMode.none:
        return false;
      case McpPersonaScopeMode.inheritGlobal:
        return server.exposeGlobally;
      case McpPersonaScopeMode.custom:
        final allowedIds = persona.allowedMcpServerIds ?? const [];
        if (allowedIds.contains(server.id)) {
          return true;
        }
        // If custom mode specifies explicit allowedMcpTools without server IDs,
        // permit servers that own any listed tool.
        final allowedTools = persona.allowedMcpTools ?? const [];
        if (allowedIds.isEmpty && allowedTools.isNotEmpty) {
          return server.cachedTools.any((tool) {
            final exposed = exposedNameFor(server, tool.name);
            return allowedTools.contains(exposed) ||
                allowedTools.contains('mcp__${server.slug}__${tool.name}');
          });
        }
        return false;
    }
  }

  bool isToolEligibleForPersona(
    McpServerConfig server,
    McpToolDescriptor tool, {
    AgentPersona? persona,
    required TaskOriginContext origin,
  }) {
    if (!isServerEligibleForPersona(server, persona: persona, origin: origin)) {
      return false;
    }
    if (server.disabledToolNames.contains(tool.name)) return false;

    if (origin.channel == TaskOriginChannel.routineAutomated) {
      final policy = server.effectivePolicyFor(tool);
      if (!policy.allowInBackground) return false;
    }

    if (persona != null &&
        persona.mcpScopeMode == McpPersonaScopeMode.custom &&
        persona.allowedMcpTools != null &&
        persona.allowedMcpTools!.isNotEmpty) {
      final exposed = exposedNameFor(server, tool.name);
      final rawForm = 'mcp__${server.slug}__${tool.name}';
      return persona.allowedMcpTools!.contains(exposed) ||
          persona.allowedMcpTools!.contains(rawForm);
    }

    return true;
  }

  List<McpServerConfig> eligibleServers({
    AgentPersona? persona,
    required TaskOriginContext origin,
  }) {
    return _servers
        .where(
          (s) => isServerEligibleForPersona(s, persona: persona, origin: origin),
        )
        .toList();
  }

  List<ResolvedMcpToolTarget> eligibleTools({
    AgentPersona? persona,
    required TaskOriginContext origin,
  }) {
    final result = <ResolvedMcpToolTarget>[];
    final explicitAllowed = persona?.allowedMcpTools?.toSet() ?? const <String>{};

    for (final server in _servers) {
      if (!isServerEligibleForPersona(server, persona: persona, origin: origin)) {
        continue;
      }
      final sortedTools = List<McpToolDescriptor>.from(server.cachedTools)
        ..sort((a, b) {
          final expA = exposedNameFor(server, a.name);
          final expB = exposedNameFor(server, b.name);
          final aExplicit = explicitAllowed.contains(expA) ||
              explicitAllowed.contains('mcp__${server.slug}__${a.name}');
          final bExplicit = explicitAllowed.contains(expB) ||
              explicitAllowed.contains('mcp__${server.slug}__${b.name}');
          if (aExplicit != bExplicit) return aExplicit ? -1 : 1;
          return a.name.compareTo(b.name);
        });

      for (final tool in sortedTools) {
        if (!isToolEligibleForPersona(
          server,
          tool,
          persona: persona,
          origin: origin,
        )) {
          continue;
        }
        result.add(
          ResolvedMcpToolTarget(
            server: server,
            tool: tool,
            exposedName: exposedNameFor(server, tool.name),
          ),
        );
      }
    }

    // Prioritize persona-explicitly listed tools globally ahead of inherited tools.
    if (explicitAllowed.isNotEmpty) {
      result.sort((a, b) {
        final aExp = explicitAllowed.contains(a.exposedName) ||
            explicitAllowed.contains('mcp__${a.server.slug}__${a.tool.name}');
        final bExp = explicitAllowed.contains(b.exposedName) ||
            explicitAllowed.contains('mcp__${b.server.slug}__${b.tool.name}');
        if (aExp != bExp) return aExp ? -1 : 1;
        return 0;
      });
    }

    return result;
  }

  bool hasEligibleResources({
    AgentPersona? persona,
    required TaskOriginContext origin,
  }) {
    return eligibleServers(persona: persona, origin: origin).any(
      (s) => s.cachedResources.isNotEmpty || s.cachedResourceTemplates.isNotEmpty,
    );
  }

  bool hasEligiblePrompts({
    AgentPersona? persona,
    required TaskOriginContext origin,
  }) {
    return eligibleServers(persona: persona, origin: origin)
        .any((s) => s.cachedPrompts.isNotEmpty);
  }

  /// Concise summary injected into [PersonaRouterService] and [LlmComposerService]
  /// so Auto-Persona routing and skill composition see persona MCP capabilities.
  List<String> summarizePersonaMcpCapabilities(
    AgentPersona persona, {
    bool includeDescriptions = false,
  }) {
    if (!_mcpEnabled) return const [];
    final origin = TaskOriginContext.homeChat();
    final tools = eligibleTools(persona: persona, origin: origin);
    if (tools.isEmpty) return const [];
    final byServer = <String, ({String name, List<String> entries})>{};
    for (final entry in tools) {
      final bucket = byServer.putIfAbsent(
        entry.server.slug,
        () => (name: entry.server.name, entries: []),
      );
      if (includeDescriptions && entry.tool.description.trim().isNotEmpty) {
        final d = entry.tool.description.trim();
        final short = d.length > 60 ? '${d.substring(0, 57)}...' : d;
        bucket.entries.add('${entry.exposedName} ($short)');
      } else {
        bucket.entries.add(entry.exposedName);
      }
    }
    return byServer.entries.map((e) {
      final limit = includeDescriptions ? 8 : 5;
      final preview = e.value.entries.take(limit).join(', ');
      final extra = e.value.entries.length > limit
          ? ' (+${e.value.entries.length - limit} more)'
          : '';
      return '${e.value.name} [${e.key}]: $preview$extra';
    }).toList();
  }

  /// Semantic domain keywords drawn from a persona's eligible MCP servers,
  /// tool names/descriptions, resources, and custom guidance for heuristic routing.
  List<String> personaMcpSearchTexts(AgentPersona persona) {
    if (!_mcpEnabled) return const [];
    final origin = TaskOriginContext.homeChat();
    final tools = eligibleTools(persona: persona, origin: origin);
    if (tools.isEmpty &&
        !hasEligibleResources(persona: persona, origin: origin) &&
        !hasEligiblePrompts(persona: persona, origin: origin)) {
      return const [];
    }
    final texts = <String>[
      if (persona.mcpUsageGuidance != null &&
          persona.mcpUsageGuidance!.trim().isNotEmpty)
        persona.mcpUsageGuidance!.trim(),
    ];
    for (final entry in tools) {
      texts.add(entry.server.name);
      texts.add(entry.server.slug);
      texts.add(entry.tool.name);
      if (entry.tool.description.trim().isNotEmpty) {
        texts.add(entry.tool.description.trim());
      }
    }
    return texts;
  }
}
