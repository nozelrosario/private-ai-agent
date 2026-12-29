import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../models/agent_persona.dart';
import '../models/agent_tool.dart';
import '../models/mcp_server.dart';
import 'alarm_service.dart';
import 'app_launcher_service.dart';
import 'communication_service.dart';
import 'contacts_service.dart';
import 'device_tools_service.dart';
import 'hardware_settings_service.dart';
import 'mcp_auth_provider.dart';
import 'mcp_client_service.dart';
import 'mcp_server_service.dart';
import 'prompt_context_optimizer.dart';
import 'screen_automation_service.dart';
import 'shizuku_service.dart';
import 'system_control_service.dart';

typedef DestructiveConfirmCallback = Future<bool> Function(String question);
typedef DeliverMediaCallback = Future<bool> Function(TaskAttachment attachment);

/// Unified catalog, prompt builder, safety gate, and execution dispatcher
/// for all native filesystem, media, camera/hardware, telemetry, and OS tools
/// shared across [ActionHandler], [TaskExecutor], [AiService], and [LlmComposerService].
class AgentToolRegistry {
  final DeviceToolsService _deviceTools;
  final ScreenAutomationService _screenAutomation;
  final AppLauncherService _appLauncher;
  final ContactsService _contacts;
  final CommunicationService _communication;
  final AlarmService _alarm;
  final SystemControlService _systemControl;
  final ShizukuService _shizuku;
  final HardwareSettingsService _hardwareSettings;
  final McpServerService _mcpServers;
  final McpClientService _mcpClient;

  AgentToolRegistry({
    DeviceToolsService? deviceTools,
    ScreenAutomationService? screenAutomation,
    AppLauncherService? appLauncher,
    ContactsService? contacts,
    CommunicationService? communication,
    AlarmService? alarm,
    SystemControlService? systemControl,
    ShizukuService? shizuku,
    HardwareSettingsService? hardwareSettings,
    McpServerService? mcpServers,
    McpClientService? mcpClient,
  })  : _deviceTools = deviceTools ?? DeviceToolsService(),
        _screenAutomation = screenAutomation ?? ScreenAutomationService(),
        _appLauncher = appLauncher ?? AppLauncherService(),
        _contacts = contacts ?? ContactsService(),
        _communication = communication ?? CommunicationService(),
        _alarm = alarm ?? AlarmService(),
        _systemControl = systemControl ?? SystemControlService(),
        _shizuku = shizuku ?? ShizukuService(),
        _hardwareSettings = hardwareSettings ?? HardwareSettingsService(),
        _mcpServers = mcpServers ?? McpServerService(),
        _mcpClient = mcpClient ??
            McpClientService(
              authProvider: (mcpServers ?? McpServerService()).createAuthProvider(),
            );

  static const List<AgentToolDefinition> definitions = [
    // ─── File System & Media ─────────────────────────────────────────────
    AgentToolDefinition(
      name: 'list_files',
      category: 'File System & Media',
      paramsSchema:
          '{"root": "workspace|downloads|pictures|dcim|audio|saf|all", "path": "optional subpath or saf alias", "query": "optional keyword", "limit": 25}',
      description:
          'List files & granted SAF folders across App Workspace, MediaStore, and user-approved SAF trees',
    ),
    AgentToolDefinition(
      name: 'read_file',
      category: 'File System & Media',
      paramsSchema: '{"path": "workspace/... or downloads/... or saf://<alias>/... or content://...", "max_chars": 12000, "offset": 0}',
      description: 'Read UTF-8 text content from an accessible file (paginated)',
    ),
    AgentToolDefinition(
      name: 'write_file',
      category: 'File System & Media',
      paramsSchema:
          '{"path": "workspace/... or downloads/... or saf://<alias>/...", "content": "text content", "mode": "overwrite|append|create_only", "mime_type": "text/plain"}',
      description:
          'Create, overwrite, or append text files in Workspace, Downloads, or granted SAF folders',
      safetyLevel: ToolSafetyLevel.confirmOverwriteOutsideWorkspace,
    ),
    AgentToolDefinition(
      name: 'delete_file',
      category: 'File System & Media',
      paramsSchema: '{"path": "workspace/... or saf://<alias>/... or content://..."}',
      description: 'Delete a file (asks confirmation unless inside workspace/tmp/)',
      safetyLevel: ToolSafetyLevel.confirmDestructive,
    ),
    AgentToolDefinition(
      name: 'query_media',
      category: 'File System & Media',
      paramsSchema:
          '{"media_type": "photo|video|audio|document|any", "query": "optional keyword", "limit": 8, "latest": true}',
      description: 'Search device photos, videos, audio files, and Downloads via MediaStore',
    ),
    AgentToolDefinition(
      name: 'deliver_media',
      category: 'File System & Media',
      paramsSchema:
          '{"path": "file path, URI, or \'latest_capture\'", "media_type": "photo|video|audio|document|auto", "caption": "optional caption"}',
      description:
          'Send a captured photo, screenshot, audio clip, or file back to the user on the ORIGIN channel',
      allowSingleStep: false,
    ),
    // ─── Camera, Audio & Torch Hardware ──────────────────────────────────
    AgentToolDefinition(
      name: 'take_photo',
      category: 'Camera & Hardware',
      paramsSchema: '{"lens": "back|front", "flash": "auto|on|off", "quality": 90}',
      description:
          'Capture a photo directly via hardware Camera2 (saves to Pictures & returns path for deliver_media)',
    ),
    AgentToolDefinition(
      name: 'record_audio',
      category: 'Camera & Hardware',
      paramsSchema: '{"duration_seconds": 10}',
      description:
          'Record a microphone audio clip (.m4a, 1-120s) into Workspace and return its file path',
    ),
    AgentToolDefinition(
      name: 'toggle_flashlight',
      category: 'Camera & Hardware',
      paramsSchema: '{"state": "toggle|on|off"}',
      description: 'Turn the device camera flashlight/torch on, off, or toggle it',
    ),
    AgentToolDefinition(
      name: 'take_screenshot',
      category: 'Camera & Hardware',
      paramsSchema: '{}',
      description: 'Capture the current phone screen as an image',
    ),
    // ─── Device Telemetry, Location, Clipboard & Controls ────────────────
    AgentToolDefinition(
      name: 'get_device_status',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{}',
      description:
          'Read battery %, charging state, network type, free storage, RAM, volume, brightness, ringer, DND, torch, and lock state',
    ),
    AgentToolDefinition(
      name: 'get_location',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"accuracy": "high|balanced", "include_address": true}',
      description: 'Get current GPS/network coordinates and reverse-geocoded street address',
    ),
    AgentToolDefinition(
      name: 'clipboard_read',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{}',
      description: 'Read current text from the Android clipboard',
    ),
    AgentToolDefinition(
      name: 'clipboard_write',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"text": "text to copy"}',
      description: 'Copy text to the Android clipboard',
    ),
    AgentToolDefinition(
      name: 'set_volume',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"level": 50}',
      description: 'Set media volume percentage (0-100)',
      isDynamic: false,
    ),
    AgentToolDefinition(
      name: 'set_brightness',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"level": 50}',
      description: 'Set screen brightness percentage (0-100)',
      isDynamic: false,
    ),
    AgentToolDefinition(
      name: 'set_alarm',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"hour": 7, "minute": 30, "label": "Wake up"}',
      description: 'Create an alarm in the Clock app',
      isDynamic: false,
    ),
    AgentToolDefinition(
      name: 'set_timer',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"seconds": 60, "label": "Timer"}',
      description: 'Start a countdown timer',
      isDynamic: false,
    ),
    AgentToolDefinition(
      name: 'toggle_wifi',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"state": "on|off"}',
      description: 'Enable or disable Wi-Fi (via Shizuku or opens Wi-Fi panel)',
    ),
    AgentToolDefinition(
      name: 'toggle_bluetooth',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"state": "on|off"}',
      description: 'Enable or disable Bluetooth (via Shizuku or opens Bluetooth settings)',
    ),
    AgentToolDefinition(
      name: 'set_ringer_mode',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"mode": "normal|vibrate|silent"}',
      description: 'Set phone ringer mode',
    ),
    AgentToolDefinition(
      name: 'set_dnd',
      category: 'Device Telemetry & Controls',
      paramsSchema: '{"enabled": true}',
      description: 'Enable or disable Do Not Disturb mode',
    ),
    // ─── Personal Info, Notifications & OS Queries ───────────────────────
    AgentToolDefinition(
      name: 'read_notifications',
      category: 'Personal Info & OS',
      paramsSchema: '{"package_name": "optional app/pkg filter", "active_only": true, "limit": 15}',
      description: 'Read current status bar & recent notifications',
    ),
    AgentToolDefinition(
      name: 'read_sms',
      category: 'Personal Info & OS',
      paramsSchema: '{"query": "optional sender/text filter", "limit": 10}',
      description: 'Read recent SMS inbox messages',
    ),
    AgentToolDefinition(
      name: 'read_call_log',
      category: 'Personal Info & OS',
      paramsSchema: '{"query": "optional name/number", "type": "all|missed|incoming|outgoing", "limit": 10}',
      description: 'Read recent phone call history',
    ),
    AgentToolDefinition(
      name: 'list_installed_apps',
      category: 'Personal Info & OS',
      paramsSchema: '{"query": "optional filter"}',
      description: 'List installed apps and package names on the phone',
    ),
    AgentToolDefinition(
      name: 'search_contact',
      category: 'Personal Info & OS',
      paramsSchema: '{"query": "name"}',
      description: 'Search device contacts by name',
    ),
    AgentToolDefinition(
      name: 'create_contact',
      category: 'Personal Info & OS',
      paramsSchema: '{"name": "Full Name", "phone": "optional", "email": "optional"}',
      description: 'Create and save a new contact',
    ),
    AgentToolDefinition(
      name: 'run_adb_command',
      category: 'Personal Info & OS',
      paramsSchema: '{"command": "shell command"}',
      description: 'Execute an ADB shell command via Shizuku (when running)',
    ),
  ];

  static final Set<String> _supportedToolNames = {
    for (final d in definitions) d.name,
    'search_contacts',
    'send_media',
  };

  static final Set<String> _dynamicToolNames = {
    for (final d in definitions)
      if (d.isDynamic) d.name,
    'search_contacts',
    'send_media',
  };

  static bool supportsTool(String action) {
    final trimmed = action.trim();
    return _supportedToolNames.contains(trimmed) ||
        McpServerService.isMcpToolAction(trimmed);
  }

  static bool isDynamicTool(String action) {
    final trimmed = action.trim();
    return _dynamicToolNames.contains(trimmed) ||
        McpServerService.isMcpToolAction(trimmed);
  }

  static String normalizeToolName(String action) {
    final trimmed = action.trim();
    if (trimmed == 'search_contacts') return 'search_contact';
    if (trimmed == 'send_media') return 'deliver_media';
    return trimmed;
  }

  /// Returns `true` when [actionName] produces raw structured/untrusted output
  /// (MCP tools, MCP resources/prompts, or data/file lookup tools) that must be
  /// interpreted for the user instead of displayed verbatim.
  static bool requiresResultInterpretation(String actionName) {
    final normalized = normalizeToolName(actionName);
    if (McpServerService.isMcpToolAction(normalized) ||
        McpServerService.isMetaTool(normalized)) {
      return true;
    }
    return const {
      'list_files',
      'read_file',
      'query_media',
      'get_device_status',
      'get_location',
      'clipboard_read',
      'read_notifications',
      'read_sms',
      'read_call_log',
      'list_installed_apps',
    }.contains(normalized);
  }

  static String buildOriginDirective(TaskOriginContext origin) {
    return '''
ORIGIN CHANNEL: ${origin.channelLabel}
CHANNEL DELIVERY RULES:
- When the user asks to "share with me", "send me", or "send back" a photo, screenshot, audio clip, or file, ALWAYS deliver it back through ${origin.channelLabel} via `deliver_media` (for example after `take_photo`, call `deliver_media` with `{"path": "latest_capture"}`) unless the user EXPLICITLY named another app or recipient (e.g., "send on WhatsApp to Alice").
- NEVER open Android's system Share Sheet or pick WhatsApp contacts when the user simply asked you to share with them.''';
  }

  bool hasEligibleMcpCapabilities({
    AgentPersona? persona,
    required TaskOriginContext origin,
    TaskToolScope? scope,
  }) {
    if (!_mcpServers.mcpEnabled) return false;
    if (scope != null && !scope.includeMcpTools) return false;
    final allEligible = _mcpServers.eligibleTools(persona: persona, origin: origin);
    final hasTools = scope == null
        ? allEligible.isNotEmpty
        : allEligible.any(
            (e) => scope.allowsMcpTool(e.server.slug, e.exposedName, e.tool.name),
          );
    if (hasTools) return true;
    final servers = _mcpServers.eligibleServers(persona: persona, origin: origin);
    final scopedServers = scope == null
        ? servers
        : servers.where((s) => scope.allowsMcpServerSlug(s.slug));
    return scopedServers.any(
      (s) =>
          s.cachedResources.isNotEmpty ||
          s.cachedResourceTemplates.isNotEmpty ||
          s.cachedPrompts.isNotEmpty,
    );
  }

  /// Builds the persona-scoped MCP capability summary injected into top-level
  /// Agent Mode ([AiService._composeSystemPrompt]) across Chat, Telegram, and Overlay.
  String buildAgentModeMcpSection({
    AgentPersona? persona,
    TaskOriginContext? origin,
    TaskToolScope? scope,
  }) {
    final effectiveOrigin = origin ?? TaskOriginContext.homeChat();
    final mcpSection = _buildMcpToolsPromptSection(
      origin: effectiveOrigin,
      persona: persona,
      scope: scope,
    );
    if (mcpSection.isEmpty) return '';

    final buf = StringBuffer();
    if (persona != null) {
      buf.writeln(
        'ACTIVE PERSONA MCP EXTERNAL TOOLS ("${persona.name}") — PREFER OVER WEB SEARCH OR GUESSING:',
      );
    } else {
      buf.writeln('EXTERNAL MCP TOOLS — PREFER OVER WEB SEARCH OR GUESSING:');
    }
    buf.writeln(mcpSection);
    if (persona?.mcpUsageGuidance != null &&
        persona!.mcpUsageGuidance!.trim().isNotEmpty) {
      buf.writeln(
        'Persona MCP Usage Guidance: ${persona.mcpUsageGuidance!.trim()}',
      );
    }
    buf.writeln(
      'Rule: When a request seeks live external info or actions covered by these MCP tools '
      '(e.g., quotes/prices, lookups, APIs, resources), EITHER invoke the matching `mcp__*` tool directly '
      'in one JSON step (`{"action": "mcp__...", "params": {...}, "response": "..."}`) — its output will '
      'automatically be interpreted and formatted for the user — OR call `execute_task` mentioning the MCP tool '
      'for multi-step workflows. NEVER answer live external lookups from stale knowledge '
      'or instruct `execute_task` to search Chrome/Google when an MCP tool applies.',
    );
    return buf.toString().trim();
  }

  String buildTaskLoopToolsPrompt({
    TaskOriginContext? origin,
    AgentPersona? persona,
    TaskToolScope? scope,
  }) {
    final effectiveOrigin = origin ?? TaskOriginContext.homeChat();
    final buf = StringBuffer();
    if (origin != null) {
      buf.writeln(buildOriginDirective(origin));
      buf.writeln();
    }
    final mcpSection = _buildMcpToolsPromptSection(
      origin: effectiveOrigin,
      persona: persona,
      scope: scope,
    );
    if (mcpSection.isNotEmpty) {
      buf.writeln(mcpSection);
      buf.writeln();
    }

    final hiddenCategories = <String>[];
    final nativeLines = StringBuffer();
    String? lastCat;
    final seenCats = <String>{};
    for (final def in definitions) {
      if (!def.allowInTaskLoop) continue;
      final catKey = PromptContextOptimizer.categoryKeyForLabel(def.category);
      if (scope != null && !scope.allowsCategoryKey(catKey)) {
        if (seenCats.add(catKey)) hiddenCategories.add(catKey);
        continue;
      }
      if (def.category != lastCat) {
        nativeLines.writeln('[${def.category}]');
        lastCat = def.category;
      }
      nativeLines.writeln(def.toPromptLine());
    }
    if (nativeLines.isNotEmpty) {
      buf.writeln('NATIVE DEVICE, FILE SYSTEM & HARDWARE TOOLS (callable directly as "action"):');
      buf.write(nativeLines.toString());
    }

    final hiddenMcpServers = <String>[];
    if (scope != null &&
        scope.allowRequestToolsEscapeHatch &&
        _mcpServers.mcpEnabled) {
      final eligibleServers = _mcpServers.eligibleServers(
        persona: persona,
        origin: effectiveOrigin,
      );
      for (final s in eligibleServers) {
        if (!scope.allowsMcpServerSlug(s.slug)) {
          final count = s.cachedTools
              .where((t) => !s.disabledToolNames.contains(t.name))
              .length;
          hiddenMcpServers.add('${s.slug} ($count tools)');
        }
      }
    }

    if (scope != null &&
        scope.allowRequestToolsEscapeHatch &&
        (hiddenCategories.isNotEmpty || hiddenMcpServers.isNotEmpty)) {
      buf.writeln();
      buf.writeln(
        'HIDDEN TOOL GROUPS (call `request_tools` to unlock for remaining steps if needed):',
      );
      if (hiddenCategories.isNotEmpty) {
        buf.writeln('- Native categories: ${hiddenCategories.join(', ')}');
      }
      if (hiddenMcpServers.isNotEmpty) {
        buf.writeln('- MCP servers: ${hiddenMcpServers.join(', ')}');
      }
      buf.writeln(
        '- request_tools: {"categories": ["camera_hardware"], "mcp_servers": ["server_slug"]} - Unlock hidden tool schemas on demand.',
      );
    }

    final hasNative = nativeLines.isNotEmpty;
    final hasAnyMcp = mcpSection.isNotEmpty;
    if (hasNative || hasAnyMcp) {
      final mcpMentions = [
        '`mcp__*`',
        if (mcpSection.contains('mcp_read_resource')) '`mcp_read_resource`',
        if (mcpSection.contains('mcp_get_prompt')) '`mcp_get_prompt`',
      ].join(', ');
      buf.writeln(
        '\nTool Usage Guidance:\n'
        '- TOOL-FIRST PRIORITY: Before opening any app or web browser (Chrome/Google), ALWAYS check whether ${hasAnyMcp ? "an MCP EXTERNAL TOOL ($mcpMentions) or " : ""}${hasNative ? "a NATIVE TOOL above" : "a hidden tool via `request_tools`"} covers the request directly.\n'
        '- ${hasAnyMcp ? "MCP tools are available for this task: prefer calling a matching `mcp__*` tool directly as `\"action\"` instead of opening Chrome/Google Search. Note: `[askHuman]` tools automatically ask the user to confirm and remain valid to call; for `mcp__*` or data-lookup tools set `is_complete: false` so you inspect `PREVIOUS ACTION RESULT`, extract the specific facts/metrics answering the user, and respond on the next step with `\"action\": \"done\", \"is_complete\": true, \"final_response\": \"<clear formatted answer — never paste raw JSON or <mcp_untrusted_output> tags>\"`." : "Prefer direct native tools instead of fragile UI tapping whenever a native tool covers the request. For data-lookup tools, read `PREVIOUS ACTION RESULT` and summarize cleanly in `final_response`."}'
        '${scope == null || scope.allowsCategoryKey(PromptContextOptimizer.catCameraHardware) || scope.allowsCategoryKey(PromptContextOptimizer.catFilesMedia) ? "\n- Immediately after `take_photo`, `record_audio`, or `take_screenshot`, call `deliver_media` with `{\"path\": \"latest_capture\"}` to send it back to the user on ${origin?.channelLabel ?? "the current channel"}.\n- If `take_photo` fails with PERMISSION_DENIED or hardware restriction, you may fall back to `open_app` (\"Camera\"), snap the shutter, then call `query_media` (`media_type=\"photo\"`, `latest=true`) + `deliver_media`." : ""}',
      );
    }
    return buf.toString().trim();
  }

  static String formatCompactMcpSchema(Map<String, dynamic> inputSchema) {
    final rawProps = inputSchema['properties'];
    if (rawProps is! Map || rawProps.isEmpty) {
      return '{}';
    }
    final props = Map<String, dynamic>.from(rawProps);
    final rawReq = inputSchema['required'];
    final reqSet = rawReq is List
        ? rawReq.map((e) => e.toString()).toSet()
        : const <String>{};

    final orderedKeys = <String>[
      for (final k in props.keys)
        if (reqSet.contains(k.toString())) k.toString(),
      for (final k in props.keys)
        if (!reqSet.contains(k.toString())) k.toString(),
    ];

    const maxProps = 6;
    final shown = orderedKeys.take(maxProps).toList();
    final parts = <String>[];
    for (final key in shown) {
      final isReq = reqSet.contains(key);
      final rawSpec = props[key];
      var typeLabel = 'any';
      if (rawSpec is Map) {
        final enumList = rawSpec['enum'];
        if (enumList is List && enumList.isNotEmpty) {
          final preview = enumList.take(4).map((e) => e.toString()).join('|');
          final suffix = enumList.length > 4 ? '|...' : '';
          typeLabel = 'enum($preview$suffix)';
        } else if (rawSpec['type'] != null) {
          typeLabel = rawSpec['type'].toString();
        }
      }
      parts.add('"$key${isReq ? '' : '?'}": "$typeLabel"');
    }
    if (orderedKeys.length > maxProps) {
      parts.add('"...": "+${orderedKeys.length - maxProps} more"');
    }
    return '{${parts.join(', ')}}';
  }

  String _buildMcpToolsPromptSection({
    required TaskOriginContext origin,
    AgentPersona? persona,
    TaskToolScope? scope,
  }) {
    if (!_mcpServers.mcpEnabled) return '';
    if (scope != null && !scope.includeMcpTools) return '';

    final allEligible = _mcpServers.eligibleTools(persona: persona, origin: origin);
    final eligibleServers =
        _mcpServers.eligibleServers(persona: persona, origin: origin);

    if (scope != null && scope.compactMcpIndexOnly) {
      if (eligibleServers.isEmpty) return '';
      final buf = StringBuffer();
      buf.writeln(
        'MCP EXTERNAL SERVERS INDEX (call `request_tools` with `{"mcp_servers": ["slug"]}` to load full tool schemas before calling):',
      );
      for (final s in eligibleServers) {
        final fp = _mcpServers.getServerCapabilityFingerprint(
          s,
          persona: persona,
          origin: origin,
        );
        if (fp.isNotEmpty) {
          buf.writeln('- $fp');
        }
      }
      return buf.toString().trim();
    }

    final eligible = scope == null
        ? allEligible
        : allEligible
            .where(
              (entry) => scope.allowsMcpTool(
                entry.server.slug,
                entry.exposedName,
                entry.tool.name,
              ),
            )
            .toList();
    final scopedServers = scope == null
        ? eligibleServers
        : eligibleServers
            .where((s) => scope.allowsMcpServerSlug(s.slug))
            .toList();
    final hasResources = scopedServers.any(
      (s) => s.cachedResources.isNotEmpty || s.cachedResourceTemplates.isNotEmpty,
    );
    final hasPrompts = scopedServers.any((s) => s.cachedPrompts.isNotEmpty);
    if (eligible.isEmpty && !hasResources && !hasPrompts) return '';

    final buf = StringBuffer();
    buf.writeln('MCP EXTERNAL TOOLS (callable directly as "action"):');
    final cap = _mcpServers.promptToolCap;
    final shown = eligible.take(cap).toList();
    for (final entry in shown) {
      final schema = formatCompactMcpSchema(entry.tool.inputSchema);
      final desc = entry.tool.description.trim();
      final shortDesc =
          desc.length > 120 ? '${desc.substring(0, 117)}...' : desc;
      final policy = entry.server.effectivePolicyFor(entry.tool);
      final gateTag =
          policy.interactivePolicy == McpInteractivePolicy.askHuman
              ? ' [askHuman]'
              : '';
      buf.writeln(
        '- ${entry.exposedName}: $schema - [${entry.server.slug}]$gateTag ${shortDesc.isNotEmpty ? shortDesc : entry.tool.name}',
      );
    }
    if (eligible.length > cap) {
      buf.writeln(
        '... (${eligible.length - cap} additional MCP tool(s) omitted due to mcp_prompt_tool_cap=$cap).',
      );
    }
    if (hasResources) {
      buf.writeln('[MCP Resources]');
      buf.writeln(
        '- ${McpServerService.mcpListResourcesTool}: {"server_slug?": "string", "cursor?": "string"} - List available MCP resources and URI templates',
      );
      buf.writeln(
        '- ${McpServerService.mcpReadResourceTool}: {"server_slug": "string", "uri": "string"} - Read content from an MCP resource URI',
      );
    }
    if (hasPrompts) {
      buf.writeln('[MCP Prompts]');
      buf.writeln(
        '- ${McpServerService.mcpListPromptsTool}: {"server_slug?": "string", "cursor?": "string"} - List reusable MCP prompt templates',
      );
      buf.writeln(
        '- ${McpServerService.mcpGetPromptTool}: {"server_slug": "string", "name": "string", "arguments?": "object"} - Render a named MCP prompt template',
      );
    }
    return buf.toString().trim();
  }

  String buildSingleStepToolsPrompt({TaskToolScope? scope}) {
    if (scope != null && !scope.includeNativeTools) return '';
    final buf = StringBuffer();
    String? lastCat;
    for (final def in definitions) {
      if (!def.allowSingleStep) continue;
      if (scope != null &&
          !scope.allowsCategoryKey(
            PromptContextOptimizer.categoryKeyForLabel(def.category),
          )) {
        continue;
      }
      if (def.category != lastCat) {
        buf.writeln('[${def.category}]');
        lastCat = def.category;
      }
      buf.writeln(def.toPromptLine());
    }
    return buf.toString().trim();
  }

  Future<AgentToolResult> executeTool(
    String rawAction,
    Map<String, dynamic> params, {
    required TaskOriginContext originContext,
    AgentPersona? persona,
    bool allowInteractiveHitl = false,
    McpCancelToken? cancelToken,
    String? latestCapturePath,
    DestructiveConfirmCallback? confirmAction,
    DeliverMediaCallback? onDeliverMedia,
  }) async {
    final action = normalizeToolName(rawAction);

    if (McpServerService.isMetaTool(action)) {
      return _executeMcpMetaTool(
        action,
        params,
        originContext: originContext,
        persona: persona,
        allowInteractiveHitl: allowInteractiveHitl,
        cancelToken: cancelToken,
        confirmAction: confirmAction,
      );
    }

    if (action.startsWith('mcp__')) {
      return _executeMcpToolCall(
        action,
        params,
        originContext: originContext,
        persona: persona,
        allowInteractiveHitl: allowInteractiveHitl,
        cancelToken: cancelToken,
        confirmAction: confirmAction,
      );
    }

    switch (action) {
      // ─── File System & Media ───────────────────────────────────────────
      case 'list_files':
        final res = await _deviceTools.listFiles(
          root: params['root']?.toString() ?? 'all',
          path: params['path']?.toString() ?? '',
          query: params['query']?.toString() ?? '',
          limit: (params['limit'] as num?)?.toInt() ?? 25,
        );
        final files = (res['files'] as List?) ?? const [];
        final saf = (res['safFolders'] as List?) ?? const [];
        return AgentToolResult(
          success: res['error'] == null,
          message: res['error']?.toString() ??
              'Listed ${files.length} file(s) (SAF folders configured: ${saf.length}): ${jsonEncode(res)}',
          data: res,
        );

      case 'read_file':
        final path = params['path']?.toString().trim() ?? '';
        if (path.isEmpty) {
          return const AgentToolResult(
            success: false,
            message: 'read_file requires a non-empty "path".',
          );
        }
        final res = await _deviceTools.readFile(
          path,
          maxChars: (params['max_chars'] as num?)?.toInt() ?? 12000,
          offset: (params['offset'] as num?)?.toInt() ?? 0,
        );
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'Read ${res['charsRead']} chars from $path (truncated=${res['truncated']}):\n${res['content']}'
              : (res['error']?.toString() ?? 'Could not read $path.'),
          data: res,
        );

      case 'write_file':
        final path = params['path']?.toString().trim() ?? '';
        final content = params['content']?.toString() ?? '';
        final mode = params['mode']?.toString().trim().toLowerCase() ?? 'overwrite';
        final mimeType = params['mime_type']?.toString();
        if (path.isEmpty) {
          return const AgentToolResult(
            success: false,
            message: 'write_file requires a non-empty "path".',
          );
        }
        if (mode != 'create_only') {
          final existsMap = await _deviceTools.fileExists(path);
          final exists = existsMap['exists'] == true;
          final isWorkspace = existsMap['isWorkspace'] == true;
          if (exists && !isWorkspace) {
            if (confirmAction == null) {
              return AgentToolResult(
                success: false,
                message:
                    'Refused overwriting existing non-workspace file "$path" without human confirmation.',
              );
            }
            final approved = await confirmAction(
              'Overwrite existing file "$path"?',
            );
            if (!approved) {
              return AgentToolResult(
                success: false,
                message: 'User rejected overwriting "$path".',
              );
            }
          }
        }
        final res = await _deviceTools.writeFile(
          path,
          content,
          mode: mode,
          mimeType: mimeType,
        );
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'Wrote file "${res['path'] ?? path}" (${res['sizeBytes'] ?? content.length} bytes).'
              : (res['error']?.toString() ?? 'Could not write $path.'),
          data: res,
        );

      case 'delete_file':
        final path = params['path']?.toString().trim() ?? '';
        if (path.isEmpty) {
          return const AgentToolResult(
            success: false,
            message: 'delete_file requires a non-empty "path".',
          );
        }
        final isScratch = path.startsWith('workspace/tmp/');
        if (!isScratch) {
          if (confirmAction == null) {
            return AgentToolResult(
              success: false,
              message:
                  'Refused deleting "$path" without human confirmation.',
            );
          }
          final approved = await confirmAction(
            'Permanently delete "$path"?',
          );
          if (!approved) {
            return AgentToolResult(
              success: false,
              message: 'User cancelled deletion of "$path".',
            );
          }
        }
        final res = await _deviceTools.deleteFile(path);
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'Deleted "$path".'
              : (res['error']?.toString() ?? 'Could not delete "$path".'),
          data: res,
        );

      case 'query_media':
        final mediaType =
            (params['media_type']?.toString() ?? 'any').toLowerCase();
        final query = params['query']?.toString();
        final limit = (params['limit'] as num?)?.toInt() ?? 8;
        var matches = await _deviceTools.queryDeviceMedia(
          mediaType: mediaType,
          query: query,
          limit: limit,
        );
        if (matches.isEmpty) {
          matches = await _screenAutomation.queryDeviceMedia(
            mediaType: mediaType,
            query: query,
            limit: limit,
          );
        }
        if (matches.isEmpty) {
          return AgentToolResult(
            success: false,
            message: query != null && query.trim().isNotEmpty
                ? 'No matching $mediaType found for "$query".'
                : 'No $mediaType files found on device storage.',
          );
        }
        return AgentToolResult(
          success: true,
          message: 'Found ${matches.length} media item(s): ${jsonEncode(matches)}',
          data: {'items': matches, 'latest': matches.first},
        );

      case 'deliver_media':
        return await _handleDeliverMedia(
          params,
          originContext: originContext,
          latestCapturePath: latestCapturePath,
          onDeliverMedia: onDeliverMedia,
        );

      // ─── Camera, Audio & Torch Hardware ────────────────────────────────
      case 'take_photo':
        if (originContext.channel == TaskOriginChannel.routineAutomated &&
            !_hardwareSettings.allowBackgroundCamera) {
          return const AgentToolResult(
            success: false,
            message:
                'Background camera access for automated routines is disabled in Settings.',
          );
        }
        final res = await _deviceTools.takePhoto(
          lens: params['lens']?.toString() ?? 'back',
          flash: params['flash']?.toString() ?? 'auto',
          quality: (params['quality'] as num?)?.toInt() ?? 90,
          allowBackgroundFallback: true,
        );
        if (res['success'] == true) {
          final path = res['path']?.toString() ?? '';
          final fileName = res['fileName']?.toString() ?? 'photo.jpg';
          final att = TaskAttachment(
            path: path,
            fileName: fileName,
            mediaType: 'photo',
            mimeType: 'image/jpeg',
            sourceTool: 'take_photo',
          );
          return AgentToolResult(
            success: true,
            message:
                'Captured ${res['lens'] ?? 'back'} photo saved at "$path" (${res['sizeBytes']} bytes). Call deliver_media with {"path": "latest_capture"} to share it on ${originContext.channelLabel}.',
            data: res,
            attachment: att,
          );
        }
        final errCode = res['errorCode']?.toString() ?? '';
        final baseErr = res['error']?.toString() ?? 'Camera capture failed.';
        return AgentToolResult(
          success: false,
          message: '$baseErr (${errCode.isEmpty ? "CAMERA_ERROR" : errCode}). '
              'Fallback: you can open the stock Camera app with open_app ("Camera"), capture the photo, then call query_media ("photo") + deliver_media.',
          data: res,
        );

      case 'record_audio':
        if (originContext.channel == TaskOriginChannel.routineAutomated &&
            !_hardwareSettings.allowBackgroundMic) {
          return const AgentToolResult(
            success: false,
            message:
                'Background microphone access for automated routines is disabled in Settings.',
          );
        }
        final dur = (params['duration_seconds'] as num?)?.toInt() ?? 10;
        final res = await _deviceTools.recordAudio(
          durationSeconds: dur,
          allowBackgroundFallback: true,
        );
        if (res['success'] == true) {
          final path = res['path']?.toString() ?? '';
          final fileName = res['fileName']?.toString() ?? 'recording.m4a';
          final att = TaskAttachment(
            path: path,
            fileName: fileName,
            mediaType: 'audio',
            mimeType: 'audio/mp4',
            sourceTool: 'record_audio',
          );
          return AgentToolResult(
            success: true,
            message:
                'Recorded ${res['durationSeconds']}s audio clip at "$path". Call deliver_media with {"path": "latest_capture"} to send it back.',
            data: res,
            attachment: att,
          );
        }
        return AgentToolResult(
          success: false,
          message: res['error']?.toString() ?? 'Audio recording failed.',
          data: res,
        );

      case 'toggle_flashlight':
        final res = await _deviceTools.toggleFlashlight(
          state: params['state']?.toString() ?? 'toggle',
        );
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'Flashlight turned ${res['enabled'] == true ? 'ON' : 'OFF'}.'
              : (res['error']?.toString() ?? 'Could not toggle flashlight.'),
          data: res,
        );

      case 'take_screenshot':
        final base64Img = await _screenAutomation.takeScreenshot();
        if (base64Img == null || base64Img.isEmpty) {
          return const AgentToolResult(
            success: false,
            message:
                'Could not capture screenshot. Ensure Accessibility Service is active on Android 11+.',
          );
        }
        final savedPath = await _persistScreenshotBytes(base64Decode(base64Img));
        final fileName = savedPath != null
            ? savedPath.split('/').last
            : 'screenshot_${DateTime.now().millisecondsSinceEpoch}.jpg';
        final att = TaskAttachment(
          path: savedPath ?? '',
          fileName: fileName,
          mediaType: 'photo',
          mimeType: 'image/jpeg',
          sourceTool: 'take_screenshot',
          base64Data: base64Img,
        );
        return AgentToolResult(
          success: true,
          message: savedPath != null
              ? 'Screenshot captured and saved at "$savedPath".'
              : 'Screenshot captured successfully.',
          data: {
            'media_type': 'screenshot',
            'base64': base64Img,
            if (savedPath != null) 'path': savedPath,
          },
          attachment: att,
        );

      // ─── Telemetry, Location, Clipboard & Controls ─────────────────────
      case 'get_device_status':
        final res = await _deviceTools.getDeviceStatus();
        return AgentToolResult(
          success: res['error'] == null,
          message: res['error']?.toString() ?? 'Device status: ${jsonEncode(res)}',
          data: res,
        );

      case 'get_location':
        if (originContext.channel == TaskOriginChannel.routineAutomated &&
            !_hardwareSettings.allowBackgroundLocation) {
          return const AgentToolResult(
            success: false,
            message:
                'Background location access for automated routines is disabled in Settings.',
          );
        }
        final res = await _deviceTools.getLocation(
          accuracy: params['accuracy']?.toString() ?? 'high',
          includeAddress: params['include_address'] != false,
        );
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'Location: (${res['latitude']}, ${res['longitude']}) ±${res['accuracyMeters']}m'
                  '${(res['address']?.toString().isNotEmpty ?? false) ? ' — ${res['address']}' : ''}'
              : (res['error']?.toString() ?? 'Could not retrieve location.'),
          data: res,
        );

      case 'clipboard_read':
        final res = await _deviceTools.clipboardRead();
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? (res['isEmpty'] == true
                  ? 'Clipboard is empty.'
                  : 'Clipboard text: "${res['text']}"')
              : (res['error']?.toString() ?? 'Could not read clipboard.'),
          data: res,
        );

      case 'clipboard_write':
        final text = params['text']?.toString() ?? '';
        final res = await _deviceTools.clipboardWrite(text);
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'Copied ${text.length} characters to clipboard.'
              : (res['error']?.toString() ?? 'Could not write clipboard.'),
          data: res,
        );

      case 'set_volume':
        final lvl = (params['level'] as num?)?.toInt() ?? 50;
        final msg = await _systemControl.setVolume(lvl);
        return AgentToolResult(
          success: !msg.startsWith('Error'),
          message: msg,
          isDynamic: false,
        );

      case 'set_brightness':
        final lvl = (params['level'] as num?)?.toInt() ?? 50;
        final msg = await _systemControl.setBrightness(lvl);
        return AgentToolResult(
          success: !msg.startsWith('Error'),
          message: msg,
          isDynamic: false,
        );

      case 'set_alarm':
        final msg = await _alarm.setAlarm(
          hour: (params['hour'] as num?)?.toInt() ?? 0,
          minute: (params['minute'] as num?)?.toInt() ?? 0,
          label: params['label']?.toString(),
        );
        return AgentToolResult(
          success: !msg.startsWith('Error') && !msg.startsWith('Cannot'),
          message: msg,
          isDynamic: false,
        );

      case 'set_timer':
        final msg = await _alarm.setTimer(
          seconds: (params['seconds'] as num?)?.toInt() ?? 60,
          label: params['label']?.toString(),
        );
        return AgentToolResult(
          success: !msg.startsWith('Error') && !msg.startsWith('Cannot'),
          message: msg,
          isDynamic: false,
        );

      case 'toggle_wifi':
        final enable =
            (params['state']?.toString().trim().toLowerCase() ?? 'on') != 'off';
        if (await _shizuku.checkAvailability() && _shizuku.hasPermission) {
          final out = await _shizuku.toggleWifi(enable);
          return AgentToolResult(success: true, message: 'Wi-Fi ${enable ? 'enabled' : 'disabled'}: $out');
        }
        await _deviceTools.openWifiPanel();
        return AgentToolResult(
          success: true,
          message:
              'Shizuku is unavailable for silent Wi-Fi toggle; opened Android Wi-Fi quick panel so you can tap Wi-Fi if needed.',
        );

      case 'toggle_bluetooth':
        final enable =
            (params['state']?.toString().trim().toLowerCase() ?? 'on') != 'off';
        if (await _shizuku.checkAvailability() && _shizuku.hasPermission) {
          final out = await _shizuku.toggleBluetooth(enable);
          return AgentToolResult(
            success: true,
            message: 'Bluetooth ${enable ? 'enabled' : 'disabled'}: $out',
          );
        }
        await _deviceTools.openBluetoothSettings();
        return const AgentToolResult(
          success: true,
          message:
              'Shizuku is unavailable for silent Bluetooth toggle; opened Bluetooth settings.',
        );

      case 'set_ringer_mode':
        final mode = params['mode']?.toString() ?? 'normal';
        final res = await _deviceTools.setRingerMode(mode);
        return AgentToolResult(
          success: res['success'] == true,
          message: res['success'] == true
              ? 'Ringer mode set to "$mode".'
              : (res['error']?.toString() ?? 'Could not set ringer mode.'),
          data: res,
        );

      case 'set_dnd':
        final enabled = params['enabled'] != false;
        final res = await _deviceTools.setDnd(enabled);
        return AgentToolResult(
          success: res['success'] == true,
          message: res['success'] == true
              ? 'Do Not Disturb ${enabled ? 'enabled' : 'disabled'}.'
              : (res['error']?.toString() ?? 'Could not update Do Not Disturb.'),
          data: res,
        );

      // ─── Personal Info & OS Queries ────────────────────────────────────
      case 'read_notifications':
        final res = await _deviceTools.readNotifications(
          packageName: params['package_name']?.toString(),
          activeOnly: params['active_only'] != false,
          limit: (params['limit'] as num?)?.toInt() ?? 15,
        );
        final ok = res['enabled'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'Notifications (${res['count'] ?? 0}): ${jsonEncode(res['notifications'])}'
              : (res['error']?.toString() ?? 'Notification access not enabled.'),
          data: res,
        );

      case 'read_sms':
        final res = await _deviceTools.readSms(
          query: params['query']?.toString(),
          limit: (params['limit'] as num?)?.toInt() ?? 10,
        );
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'SMS messages (${res['count'] ?? 0}): ${jsonEncode(res['messages'])}'
              : (res['error']?.toString() ?? 'Could not read SMS.'),
          data: res,
        );

      case 'read_call_log':
        final res = await _deviceTools.readCallLog(
          query: params['query']?.toString(),
          type: params['type']?.toString() ?? 'all',
          limit: (params['limit'] as num?)?.toInt() ?? 10,
        );
        final ok = res['success'] == true;
        return AgentToolResult(
          success: ok,
          message: ok
              ? 'Call logs (${res['count'] ?? 0}): ${jsonEncode(res['calls'])}'
              : (res['error']?.toString() ?? 'Could not read call log.'),
          data: res,
        );

      case 'list_installed_apps':
        final query = params['query']?.toString().trim().toLowerCase() ?? '';
        final apps = await _appLauncher.getInstalledApps();
        final filtered = apps
            .where((a) =>
                query.isEmpty ||
                a.name.toLowerCase().contains(query) ||
                a.packageName.toLowerCase().contains(query))
            .take(40)
            .map((a) => {'name': a.name, 'package': a.packageName})
            .toList();
        return AgentToolResult(
          success: true,
          message: 'Installed apps (${filtered.length}): ${jsonEncode(filtered)}',
          data: {'apps': filtered},
        );

      case 'search_contact':
        final msg = await _contacts.searchAndFormat(params['query']?.toString() ?? '');
        return AgentToolResult(
          success: !msg.startsWith('No contacts found'),
          message: msg,
        );

      case 'create_contact':
        final res = await _contacts.createContact(
          name: params['name']?.toString() ?? '',
          phone: params['phone']?.toString(),
          email: params['email']?.toString(),
        );
        return AgentToolResult(success: res.success, message: res.message);

      case 'run_adb_command':
        final cmd = params['command']?.toString() ?? '';
        final out = await _shizuku.runCommand(cmd);
        final ok = !out.startsWith('Shizuku is not running') &&
            !out.startsWith('Shizuku permission denied') &&
            !out.startsWith('Error running command');
        return AgentToolResult(success: ok, message: out);

      default:
        return AgentToolResult(
          success: false,
          message: 'Unsupported tool "$action".',
        );
    }
  }

  Future<AgentToolResult> _handleDeliverMedia(
    Map<String, dynamic> params, {
    required TaskOriginContext originContext,
    String? latestCapturePath,
    DeliverMediaCallback? onDeliverMedia,
  }) async {
    var requestedPath = params['path']?.toString().trim() ?? '';
    final requestedType =
        (params['media_type']?.toString().trim().toLowerCase() ?? 'auto');
    final caption = params['caption']?.toString().trim();
    final query = params['query']?.toString().trim();

    if (requestedPath.isEmpty ||
        requestedPath == 'latest_capture' ||
        requestedPath == 'last_file') {
      if (latestCapturePath != null && latestCapturePath.trim().isNotEmpty) {
        requestedPath = latestCapturePath.trim();
      } else {
        // Fallback: query newest matching media via MediaStore if no in-run capture exists
        final lookupType = requestedType == 'auto' ? 'any' : requestedType;
        var matches = await _deviceTools.queryDeviceMedia(
          mediaType: lookupType,
          query: query,
          limit: 5,
        );
        if (matches.isEmpty) {
          matches = await _screenAutomation.queryDeviceMedia(
            mediaType: lookupType,
            query: query,
            limit: 5,
          );
        }
        if (matches.isEmpty) {
          return const AgentToolResult(
            success: false,
            message:
                'No captured photo/file or matching MediaStore file found to deliver.',
          );
        }
        final first = matches.first;
        requestedPath = first['uri']?.toString() ?? '';
      }
    }

    if (requestedPath.isEmpty) {
      return const AgentToolResult(
        success: false,
        message: 'deliver_media requires a valid "path" or prior capture.',
      );
    }

    // Materialize content:// / saf:// / downloads/ URIs into readable local cache
    String localPath = requestedPath;
    final needsCacheCopy = requestedPath.startsWith('content://') ||
        requestedPath.startsWith('saf://') ||
        requestedPath.startsWith('downloads/');
    if (needsCacheCopy) {
      String? cached = await _deviceTools.copyMediaToCache(requestedPath);
      cached ??= await _screenAutomation.copyMediaToCache(requestedPath);
      if (cached == null || cached.isEmpty) {
        return AgentToolResult(
          success: false,
          message:
              'Could not prepare "$requestedPath" for delivery (check storage/SAF permissions or 50MB size limit).',
        );
      }
      localPath = cached;
    }

    final fileName = localPath.split('/').last;
    final inferredType = (requestedType == 'auto' || requestedType.isEmpty)
        ? inferMediaType(fileName)
        : (requestedType == 'image' ? 'photo' : requestedType);

    var attachment = TaskAttachment(
      path: localPath,
      fileName: fileName,
      mediaType: inferredType,
      caption: caption,
      sourceTool: 'deliver_media',
    );

    bool deliveredLive = false;
    if (onDeliverMedia != null) {
      deliveredLive = await onDeliverMedia(attachment);
      if (deliveredLive) {
        attachment = attachment.copyWith(deliveredLive: true);
      }
    }

    return AgentToolResult(
      success: true,
      message: deliveredLive
          ? 'Delivered $inferredType "$fileName" directly to ${originContext.channelLabel}.'
          : 'Prepared $inferredType "$fileName" for delivery on ${originContext.channelLabel}.',
      data: {
        'media_type': inferredType,
        'file_path': localPath,
        'file_name': fileName,
        'delivered_live': deliveredLive,
      },
      attachment: attachment,
    );
  }

  /// Legacy single-step helper exposed for [ActionHandler] backward compatibility
  /// with external SMS/call/email/URL/app intents.
  Future<String> executeLegacyCommunicationOrApp({
    required String action,
    required Map<String, dynamic> params,
  }) async {
    switch (action) {
      case 'open_app':
        return _appLauncher.openApp(params['app_name']?.toString() ?? '');
      case 'launch_package':
        return _appLauncher.openPackage(params['package_name']?.toString() ?? '');
      case 'make_call':
        return _communication.makeCall(
          contactName: params['contact_name']?.toString(),
          phoneNumber: params['phone_number']?.toString(),
        );
      case 'send_sms':
        return _communication.sendSms(
          contactName: params['contact_name']?.toString(),
          phoneNumber: params['phone_number']?.toString(),
          message: params['message']?.toString() ?? '',
        );
      case 'send_email':
        return _communication.sendEmail(
          to: params['to']?.toString() ?? '',
          subject: params['subject']?.toString(),
          body: params['body']?.toString(),
        );
      case 'open_url':
        return _appLauncher.openUrl(params['url']?.toString() ?? '');
      default:
        return '';
    }
  }

  static String inferMediaType(String fileName) {
    final ext = fileName.split('.').last.toLowerCase();
    if (const {'jpg', 'jpeg', 'png', 'webp', 'gif', 'heic'}.contains(ext)) {
      return 'photo';
    }
    if (const {'mp4', 'mov', 'mkv', 'webm', '3gp', 'avi'}.contains(ext)) {
      return 'video';
    }
    if (const {'m4a', 'mp3', 'wav', 'ogg', 'aac', 'opus', 'flac'}
        .contains(ext)) {
      return 'audio';
    }
    return 'document';
  }

  Future<String?> _persistScreenshotBytes(List<int> bytes) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final capDir = Directory('${dir.path}/agent_workspace/captures');
      if (!await capDir.exists()) {
        await capDir.create(recursive: true);
      }
      final file = File(
        '${capDir.path}/screenshot_${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      await file.writeAsBytes(bytes, flush: true);
      return file.path;
    } catch (_) {
      return null;
    }
  }

  Future<AgentToolResult> _executeMcpToolCall(
    String action,
    Map<String, dynamic> params, {
    required TaskOriginContext originContext,
    AgentPersona? persona,
    required bool allowInteractiveHitl,
    McpCancelToken? cancelToken,
    DestructiveConfirmCallback? confirmAction,
  }) async {
    if (!_mcpServers.mcpEnabled) {
      return const AgentToolResult(
        success: false,
        message: 'MCP integration is globally disabled in Settings -> MCP Servers.',
      );
    }
    final target = _mcpServers.resolveToolTarget(action);
    if (target == null) {
      return AgentToolResult(
        success: false,
        message:
            'MCP tool "$action" is not configured or its server capabilities are not cached.',
      );
    }
    if (!target.server.isEnabled) {
      return AgentToolResult(
        success: false,
        message: 'MCP server "${target.server.name}" is disabled.',
      );
    }
    if (originContext.channel == TaskOriginChannel.routineAutomated &&
        !_mcpServers.allowMcpInBackground) {
      return const AgentToolResult(
        success: false,
        message: 'MCP calls are blocked in automated background routines.',
      );
    }
    if (!_mcpServers.isToolEligibleForPersona(
      target.server,
      target.tool,
      persona: persona,
      origin: originContext,
    )) {
      return AgentToolResult(
        success: false,
        message:
            'MCP tool "${target.exposedName}" is not permitted for the active persona or execution channel.',
      );
    }

    final policy = target.server.effectivePolicyFor(target.tool);
    if (policy.interactivePolicy == McpInteractivePolicy.askHuman) {
      if (!allowInteractiveHitl || confirmAction == null) {
        return AgentToolResult(
          success: false,
          message:
              'Blocked "${target.exposedName}" on "${target.server.name}": interactive human confirmation (In-App or Telegram HITL) is unavailable.',
        );
      }
      final redacted = McpSecretRedactor.redactArguments(params);
      final argsJson = jsonEncode(redacted);
      final argsSummary =
          argsJson.length > 350 ? '${argsJson.substring(0, 347)}...' : argsJson;
      final approved = await confirmAction(
        'Approve MCP tool "${target.tool.name}" on "${target.server.name}"?\nArgs: $argsSummary',
      );
      if (!approved) {
        return AgentToolResult(
          success: false,
          message:
              'Human denied MCP tool "${target.tool.name}" on "${target.server.name}".',
        );
      }
    }

    final token = cancelToken ?? McpCancelToken();
    _mcpServers.registerActiveCancelToken(target.server.id, token);
    try {
      final result = await _mcpClient.callTool(
        target.server,
        rawToolName: target.tool.name,
        arguments: params,
        cancelToken: token,
      );
      return result;
    } on McpClientException catch (e) {
      await _mcpServers.recordServerError(
        target.server.id,
        message: e.message,
        kind: e.kind,
      );
      return AgentToolResult(
        success: false,
        message: e.toString(),
        data: {
          'server_slug': e.serverSlug,
          'error_kind': e.kind.storageValue,
          if (e.httpStatus != null) 'http_status': e.httpStatus,
          if (e.jsonRpcCode != null) 'json_rpc_code': e.jsonRpcCode,
        },
      );
    } finally {
      _mcpServers.unregisterActiveCancelToken(target.server.id, token);
    }
  }

  Future<AgentToolResult> _executeMcpMetaTool(
    String action,
    Map<String, dynamic> params, {
    required TaskOriginContext originContext,
    AgentPersona? persona,
    required bool allowInteractiveHitl,
    McpCancelToken? cancelToken,
    DestructiveConfirmCallback? confirmAction,
  }) async {
    if (!_mcpServers.mcpEnabled) {
      return const AgentToolResult(
        success: false,
        message: 'MCP integration is globally disabled in Settings -> MCP Servers.',
      );
    }
    if (originContext.channel == TaskOriginChannel.routineAutomated &&
        !_mcpServers.allowMcpInBackground) {
      return const AgentToolResult(
        success: false,
        message: 'MCP meta-tools are blocked in automated background routines.',
      );
    }

    final eligible = _mcpServers.eligibleServers(
      persona: persona,
      origin: originContext,
    );
    if (eligible.isEmpty) {
      return const AgentToolResult(
        success: false,
        message: 'No enabled MCP servers are available for the active persona.',
      );
    }

    final requestedSlug = params['server_slug']?.toString().trim() ?? '';
    McpServerConfig? resolveSingleServer() {
      if (requestedSlug.isNotEmpty) {
        for (final s in eligible) {
          if (s.slug == requestedSlug) return s;
        }
        return null;
      }
      if (eligible.length == 1) return eligible.first;
      return null;
    }

    final token = cancelToken ?? McpCancelToken();

    try {
      switch (action) {
        case McpServerService.mcpListResourcesTool:
          if (requestedSlug.isNotEmpty) {
            final server = resolveSingleServer();
            if (server == null) {
              return AgentToolResult(
                success: false,
                message: 'MCP server "$requestedSlug" is not eligible or enabled.',
              );
            }
            _mcpServers.registerActiveCancelToken(server.id, token);
            try {
              final cursor = params['cursor']?.toString();
              final res = await _mcpClient.listResources(
                server,
                cursor: cursor,
                cancelToken: token,
              );
              return AgentToolResult(
                success: true,
                message: jsonEncode({'server_slug': server.slug, ...res}),
                data: {'server_slug': server.slug, ...res},
              );
            } finally {
              _mcpServers.unregisterActiveCancelToken(server.id, token);
            }
          }
          final combined = [
            for (final s in eligible)
              {
                'server_slug': s.slug,
                'resources': s.cachedResources.map((r) => r.toJson()).toList(),
                'resource_templates':
                    s.cachedResourceTemplates.map((t) => t.toJson()).toList(),
              },
          ];
          return AgentToolResult(
            success: true,
            message: jsonEncode({'servers': combined}),
            data: {'servers': combined},
          );

        case McpServerService.mcpReadResourceTool:
          final server = resolveSingleServer();
          final uri = params['uri']?.toString().trim() ?? '';
          if (server == null) {
            return AgentToolResult(
              success: false,
              message: 'mcp_read_resource requires an eligible "server_slug".',
            );
          }
          if (uri.isEmpty) {
            return const AgentToolResult(
              success: false,
              message: 'mcp_read_resource requires a non-empty "uri".',
            );
          }
          if (server.defaultToolPolicy == McpInteractivePolicy.askHuman) {
            if (!allowInteractiveHitl || confirmAction == null) {
              return AgentToolResult(
                success: false,
                message:
                    'Blocked mcp_read_resource on "${server.name}": interactive human confirmation is unavailable.',
              );
            }
            final approved = await confirmAction(
              'Read MCP resource "$uri" from "${server.name}"?',
            );
            if (!approved) {
              return AgentToolResult(
                success: false,
                message: 'Human denied reading MCP resource "$uri".',
              );
            }
          }
          _mcpServers.registerActiveCancelToken(server.id, token);
          try {
            return await _mcpClient.readResource(
              server,
              uri: uri,
              cancelToken: token,
            );
          } finally {
            _mcpServers.unregisterActiveCancelToken(server.id, token);
          }

        case McpServerService.mcpListPromptsTool:
          if (requestedSlug.isNotEmpty) {
            final server = resolveSingleServer();
            if (server == null) {
              return AgentToolResult(
                success: false,
                message: 'MCP server "$requestedSlug" is not eligible or enabled.',
              );
            }
            _mcpServers.registerActiveCancelToken(server.id, token);
            try {
              final cursor = params['cursor']?.toString();
              final res = await _mcpClient.listPrompts(
                server,
                cursor: cursor,
                cancelToken: token,
              );
              return AgentToolResult(
                success: true,
                message: jsonEncode({'server_slug': server.slug, ...res}),
                data: {'server_slug': server.slug, ...res},
              );
            } finally {
              _mcpServers.unregisterActiveCancelToken(server.id, token);
            }
          }
          final combinedPrompts = [
            for (final s in eligible)
              {
                'server_slug': s.slug,
                'prompts': s.cachedPrompts.map((p) => p.toJson()).toList(),
              },
          ];
          return AgentToolResult(
            success: true,
            message: jsonEncode({'servers': combinedPrompts}),
            data: {'servers': combinedPrompts},
          );

        case McpServerService.mcpGetPromptTool:
          final server = resolveSingleServer();
          final name = params['name']?.toString().trim() ?? '';
          if (server == null) {
            return AgentToolResult(
              success: false,
              message: 'mcp_get_prompt requires an eligible "server_slug".',
            );
          }
          if (name.isEmpty) {
            return const AgentToolResult(
              success: false,
              message: 'mcp_get_prompt requires a non-empty "name".',
            );
          }
          final rawArgs = params['arguments'];
          final strArgs = <String, String>{};
          if (rawArgs is Map) {
            for (final e in rawArgs.entries) {
              strArgs[e.key.toString()] = e.value?.toString() ?? '';
            }
          }
          _mcpServers.registerActiveCancelToken(server.id, token);
          try {
            final res = await _mcpClient.getPrompt(
              server,
              name: name,
              arguments: strArgs,
              cancelToken: token,
            );
            final scrubbed = McpSecretRedactor.scrubText(jsonEncode(res));
            return AgentToolResult(
              success: true,
              message:
                  '<mcp_untrusted_output server="${server.slug}">\n$scrubbed\n</mcp_untrusted_output>',
              data: res,
            );
          } finally {
            _mcpServers.unregisterActiveCancelToken(server.id, token);
          }
      }
    } on McpClientException catch (e) {
      final server = requestedSlug.isNotEmpty
          ? _mcpServers.getBySlug(requestedSlug)
          : (eligible.length == 1 ? eligible.first : null);
      if (server != null) {
        await _mcpServers.recordServerError(
          server.id,
          message: e.message,
          kind: e.kind,
        );
      }
      return AgentToolResult(
        success: false,
        message: e.toString(),
        data: {
          'server_slug': e.serverSlug,
          'error_kind': e.kind.storageValue,
          if (e.httpStatus != null) 'http_status': e.httpStatus,
          if (e.jsonRpcCode != null) 'json_rpc_code': e.jsonRpcCode,
        },
      );
    }

    return AgentToolResult(
      success: false,
      message: 'Unsupported MCP meta-tool "$action".',
    );
  }
}
