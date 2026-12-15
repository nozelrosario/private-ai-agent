import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:private_agent/models/agent_persona.dart';
import 'package:private_agent/models/agent_tool.dart';
import 'package:private_agent/models/custom_skill.dart';
import 'package:private_agent/models/mcp_server.dart';
import 'package:private_agent/models/saved_skill.dart';
import 'package:private_agent/services/agent_tool_registry.dart';
import 'package:private_agent/services/ai_service.dart';
import 'package:private_agent/services/app_launcher_service.dart';
import 'package:private_agent/services/mcp_auth_provider.dart';
import 'package:private_agent/services/mcp_client_service.dart';
import 'package:private_agent/services/mcp_server_service.dart';
import 'package:private_agent/services/persona_memory_service.dart';
import 'package:private_agent/services/persona_router_service.dart';
import 'package:private_agent/services/screen_automation_service.dart';
import 'package:private_agent/services/shizuku_service.dart';
import 'package:private_agent/services/task_executor.dart';
import 'package:private_agent/services/task_history_logger.dart';
import 'package:private_agent/services/task_prompt_builder.dart';

class _RealHttpOverrides extends HttpOverrides {}

class _NoOpAiService extends AiService {
  @override
  bool get isConfigured => false;
}

class _ScriptedTaskAiService extends AiService {
  final List<String> replies;
  final List<String> systemPrompts = [];
  final List<String> userPrompts = [];
  int _idx = 0;

  _ScriptedTaskAiService(this.replies);

  @override
  bool get isConfigured => true;

  @override
  Future<AiResponse> sendTaskMessage(
    String systemPrompt,
    String prompt, {
    double? temperatureOverride,
    int? minMaxTokens,
  }) async {
    systemPrompts.add(systemPrompt);
    userPrompts.add(prompt);
    final raw = _idx < replies.length
        ? replies[_idx++]
        : jsonEncode({
            'action': 'done',
            'is_complete': true,
            'final_response': 'Completed.',
            'params': {},
          });
    return AiResponse(raw, 100);
  }
}

class _StubScreenService extends ScreenAutomationService {
  @override
  Future<bool> isServiceRunning() async => false;

  @override
  Future<bool> isScreenInteractive() async => true;

  @override
  Future<bool> isKeyguardLocked() async => false;

  @override
  Future<String?> getCurrentPackage() async => 'com.orailnoor.privateagent';

  @override
  Future<List<Map<String, dynamic>>> dumpScreen() async => const [];

  @override
  Future<String> getCompressedScreenDescription(String task) async =>
      'Current app: com.orailnoor.privateagent';

  @override
  Future<void> showToast(String message) async {}
}

class _StubAppLauncher extends AppLauncherService {}

class _StubShizuku extends ShizukuService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  final mcpService = McpServerService();
  final memoryService = PersonaMemoryService();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('mcp_safety_test_');
    TaskHistoryLogger.configureForTest(
      directoryProvider: () async => tempDir,
      skipSnapshotCleanup: true,
    );
    memoryService.configureForTest(
      directoryProvider: () async => tempDir,
      skipDiskIo: false,
    );
  });

  tearDown(() async {
    mcpService.configureForTest(
      mcpEnabled: false,
      allowBackground: false,
      initialServers: const [],
      initialSecrets: const {},
      skipDiskIo: true,
    );
    TaskHistoryLogger.configureForTest();
    memoryService.configureForTest(skipDiskIo: true);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('SkillActionTypes.normalize preserves mcp__ verbatim and AgentToolRegistry recognizes MCP tools', () {
    expect(
      SkillActionTypes.normalize('mcp__github__list_issues'),
      'mcp__github__list_issues',
    );
    expect(
      SkillActionTypes.normalize(SkillActionTypes.mcpGetPrompt),
      'mcp_get_prompt',
    );

    expect(AgentToolRegistry.supportsTool('mcp__github__list_issues'), isTrue);
    expect(AgentToolRegistry.isDynamicTool('mcp__github__list_issues'), isTrue);
    expect(AgentToolRegistry.supportsTool('mcp_read_resource'), isTrue);
    expect(AgentToolRegistry.isDynamicTool('mcp_read_resource'), isTrue);
  });

  test('annotation precedence respects destructive & explicit per-tool overrides', () {
    const server = McpServerConfig(
      id: 'srv',
      name: 'Srv',
      slug: 'srv',
      url: 'https://example.com/mcp',
      defaultToolPolicy: McpInteractivePolicy.askHuman,
      perToolPolicies: {
        'safe_but_asked': McpInteractivePolicy.askHuman,
        'forced_auto': McpInteractivePolicy.autoAllow,
      },
      perToolAllowInBackground: {
        'safe_bg_disabled': false,
        'forced_bg': true,
      },
    );

    const pureReadOnly = McpToolDescriptor(
      name: 'read_status',
      annotations: McpToolAnnotations(readOnlyHint: true),
    );
    expect(
      server.effectivePolicyFor(pureReadOnly).interactivePolicy,
      McpInteractivePolicy.autoAllow,
    );
    expect(server.effectivePolicyFor(pureReadOnly).allowInBackground, isTrue);

    const conflicting = McpToolDescriptor(
      name: 'drop_table',
      annotations: McpToolAnnotations(readOnlyHint: true, destructiveHint: true),
    );
    expect(
      server.effectivePolicyFor(conflicting).interactivePolicy,
      McpInteractivePolicy.askHuman,
    );
    expect(server.effectivePolicyFor(conflicting).allowInBackground, isFalse);

    const forcedAsk = McpToolDescriptor(
      name: 'safe_but_asked',
      annotations: McpToolAnnotations(readOnlyHint: true),
    );
    expect(
      server.effectivePolicyFor(forcedAsk).interactivePolicy,
      McpInteractivePolicy.askHuman,
    );

    const forcedAuto = McpToolDescriptor(
      name: 'forced_auto',
      annotations: McpToolAnnotations(openWorldHint: true),
    );
    expect(
      server.effectivePolicyFor(forcedAuto).interactivePolicy,
      McpInteractivePolicy.autoAllow,
    );
  });

  test('enforces persona scopes, priority sorting, and promptToolCap in TaskPromptBuilder', () {
    final globalServer = McpServerConfig(
      id: 'srv_global',
      name: 'Global',
      slug: 'global',
      url: 'https://g.example.com/mcp',
      exposeGlobally: true,
      cachedTools: List.generate(
        8,
        (i) => McpToolDescriptor(
          name: 'g_tool_$i',
          description: 'Global tool $i',
        ),
      ),
      cachedResources: const [
        McpResourceDescriptor(uri: 'res://doc', name: 'Doc'),
      ],
    );

    final privateServer = McpServerConfig(
      id: 'srv_priv',
      name: 'Private',
      slug: 'priv',
      url: 'https://p.example.com/mcp',
      exposeGlobally: false,
      cachedTools: const [
        McpToolDescriptor(name: 'a_unlisted', description: 'Unlisted'),
        McpToolDescriptor(name: 'z_explicit', description: 'Explicit'),
      ],
      cachedPrompts: const [
        McpPromptDescriptor(name: 'deploy_checklist'),
      ],
    );

    mcpService.configureForTest(
      mcpEnabled: true,
      promptToolCap: 5,
      initialServers: [globalServer, privateServer],
    );
    final registry = AgentToolRegistry(mcpServers: mcpService);

    // inheritGlobal persona sees global server only, capped at 5 tools.
    final inheritPersona = AgentPersona(
      id: 'p_inherit',
      name: 'Inherit',
      description: 'desc',
      systemPromptModifier: 'be helpful',
      mcpScopeMode: McpPersonaScopeMode.inheritGlobal,
    );
    final inheritPrompt = TaskPromptBuilder.buildTaskSystemPrompt(
      toolRegistry: registry,
      origin: TaskOriginContext.homeChat(),
      persona: inheritPersona,
    );
    expect(inheritPrompt, contains('mcp__global__g_tool_0'));
    expect(inheritPrompt, contains('omitted due to mcp_prompt_tool_cap=5'));
    expect(inheritPrompt, isNot(contains('mcp__priv__')));
    expect(inheritPrompt, contains('mcp_read_resource'));
    expect(inheritPrompt, isNot(contains('mcp_get_prompt')));

    // none persona opts out completely.
    final optOutPersona = AgentPersona(
      id: 'p_none',
      name: 'None',
      description: 'desc',
      systemPromptModifier: 'local only',
      mcpScopeMode: McpPersonaScopeMode.none,
    );
    final optOutPrompt = TaskPromptBuilder.buildTaskSystemPrompt(
      toolRegistry: registry,
      origin: TaskOriginContext.homeChat(),
      persona: optOutPersona,
    );
    expect(optOutPrompt, isNot(contains('MCP EXTERNAL TOOLS')));
    expect(optOutPrompt, isNot(contains('mcp__global__')));
    expect(optOutPrompt, isNot(contains('mcp_read_resource')));

    // custom persona scoping both servers with explicit allowedMcpTools sees only listed tool.
    final customPersona = AgentPersona(
      id: 'p_custom',
      name: 'Custom',
      description: 'desc',
      systemPromptModifier: 'custom',
      mcpScopeMode: McpPersonaScopeMode.custom,
      allowedMcpServerIds: const ['srv_priv'],
      allowedMcpTools: const ['mcp__priv__z_explicit'],
    );
    final customPrompt = TaskPromptBuilder.buildTaskSystemPrompt(
      toolRegistry: registry,
      origin: TaskOriginContext.homeChat(),
      persona: customPersona,
    );
    expect(customPrompt, contains('mcp__priv__z_explicit'));
    expect(customPrompt, isNot(contains('mcp__priv__a_unlisted')));
    expect(customPrompt, contains('mcp_get_prompt'));
  });

  test('fails closed on disabled flags and background askHuman even when confirmAction returns true', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var remoteCalls = 0;

    server.listen((req) async {
      if (req.method == 'DELETE') {
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      final rpc = jsonDecode(await utf8.decoder.bind(req).join())
          as Map<String, dynamic>;
      final method = rpc['method'] as String;
      final id = rpc['id'];
      if (method == 'notifications/initialized') {
        req.response.statusCode = 202;
        await req.response.close();
        return;
      }
      req.response.headers.contentType = ContentType.json;
      if (method == 'initialize') {
        req.response.write(jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'protocolVersion': '2025-11-25', 'capabilities': {}},
        }));
      } else if (method == 'tools/call') {
        remoteCalls++;
        final params = rpc['params'] as Map<String, dynamic>;
        req.response.write(jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'content': [
              {'type': 'text', 'text': 'ran ${params['name']}'}
            ],
          },
        }));
      }
      await req.response.close();
    });

    final srvCfg = McpServerConfig(
      id: 'srv_exec',
      name: 'Exec',
      slug: 'exec',
      url: 'http://127.0.0.1:${server.port}/mcp',
      transport: McpTransportMode.streamableHttp,
      exposeGlobally: true,
      defaultToolPolicy: McpInteractivePolicy.askHuman,
      cachedTools: const [
        McpToolDescriptor(
          name: 'read_info',
          annotations: McpToolAnnotations(readOnlyHint: true),
        ),
        McpToolDescriptor(name: 'mutate_state'),
      ],
    );

    final client = McpClientService(
      authProvider: mcpService.createAuthProvider(),
      httpClientFactory: (_) => HttpOverrides.runWithHttpOverrides(
        HttpClient.new,
        _RealHttpOverrides(),
      ),
      workspaceDirectoryProvider: () async => tempDir,
    );
    final registry = AgentToolRegistry(mcpServers: mcpService, mcpClient: client);

    // 1. Global kill-switch off.
    mcpService.configureForTest(mcpEnabled: false, initialServers: [srvCfg]);
    final offRes = await registry.executeTool(
      'mcp__exec__read_info',
      const {},
      originContext: TaskOriginContext.homeChat(),
      allowInteractiveHitl: true,
    );
    expect(offRes.success, isFalse);
    expect(remoteCalls, 0);

    // 2. Enabled globally, background routine disabled.
    mcpService.configureForTest(
      mcpEnabled: true,
      allowBackground: false,
      initialServers: [srvCfg],
    );
    final bgBlocked = await registry.executeTool(
      'mcp__exec__read_info',
      const {},
      originContext: TaskOriginContext.routine(isManual: false),
      allowInteractiveHitl: false,
      confirmAction: (_) async => true,
    );
    expect(bgBlocked.success, isFalse);
    expect(remoteCalls, 0);

    // 3. Background enabled globally, but askHuman tool in routineAutomated fails closed
    // EVEN when confirmAction returns true!
    mcpService.configureForTest(
      mcpEnabled: true,
      allowBackground: true,
      initialServers: [srvCfg],
    );
    final askHumanInBg = await registry.executeTool(
      'mcp__exec__mutate_state',
      const {},
      originContext: TaskOriginContext.routine(isManual: false),
      allowInteractiveHitl: false,
      confirmAction: (_) async => true,
    );
    expect(askHumanInBg.success, isFalse);
    expect(remoteCalls, 0);

    // 4. Read-only auto-allow tool succeeds in automated background routine.
    final readOnlyInBg = await registry.executeTool(
      'mcp__exec__read_info',
      const {},
      originContext: TaskOriginContext.routine(isManual: false),
      allowInteractiveHitl: false,
    );
    expect(readOnlyInBg.success, isTrue);
    expect(readOnlyInBg.message, contains('ran read_info'));
    expect(remoteCalls, 1);

    // 5. Interactive chat respects HITL denial then approval.
    final deniedInteractive = await registry.executeTool(
      'mcp__exec__mutate_state',
      const {'x': 1},
      originContext: TaskOriginContext.homeChat(),
      allowInteractiveHitl: true,
      confirmAction: (_) async => false,
    );
    expect(deniedInteractive.success, isFalse);
    expect(remoteCalls, 1);

    final approvedInteractive = await registry.executeTool(
      'mcp__exec__mutate_state',
      const {'x': 1},
      originContext: TaskOriginContext.homeChat(),
      allowInteractiveHitl: true,
      confirmAction: (_) async => true,
    );
    expect(approvedInteractive.success, isTrue);
    expect(approvedInteractive.message, contains('ran mutate_state'));
    expect(remoteCalls, 2);
  });

  test('McpSecretRedactor scrubs credentials across TaskHistoryLogger and PersonaMemoryService', () async {
    const secretVal = 'sk_live_very_secret_credential_987654';
    mcpService.configureForTest(
      mcpEnabled: true,
      initialServers: const [
        McpServerConfig(
          id: 'srv_sec',
          name: 'SecretServer',
          slug: 'sec',
          url: 'https://sec.example.com/mcp',
          authType: McpAuthType.bearer,
        ),
      ],
      initialSecrets: const {
        'srv_sec': McpServerSecrets(bearerToken: secretVal),
      },
    );

    await TaskHistoryLogger.logTask(
      'Fetch with Bearer $secretVal',
      'Failed',
      42,
      1,
      [
        {'error': 'HTTP 401 token $secretVal failed'}
      ],
    );
    final historyRaw = await File('${tempDir.path}/task_history.jsonl').readAsString();
    expect(historyRaw, isNot(contains(secretVal)));
    expect(historyRaw, contains('[REDACTED]'));

    final redactedArgs = McpSecretRedactor.redactArguments({
      'apiKey': 'abc1234',
      'query': 'hello $secretVal',
    });
    expect(redactedArgs['apiKey'], '[REDACTED]');
    expect(redactedArgs['query'], 'hello [REDACTED]');

    final persona = AgentPersona(
      id: 'p_mem_sec',
      name: 'MemSec',
      description: 'desc',
      systemPromptModifier: 'mod',
      memoryConfig: const PersonaMemoryConfig(enabled: true),
    );
    await memoryService.recordExecution(
      persona: persona,
      aiService: _NoOpAiService(),
      source: 'test',
      goalOrQuery: 'Call header $secretVal',
      outcome: 'Success',
      finalReply: 'Leaked $secretVal in reply',
      observations: [
        {'step': 1, 'output': 'Obs with $secretVal'}
      ],
      triggerAutoCondense: false,
    );

    final memFile = File('${tempDir.path}/persona_memories/p_mem_sec.json');
    expect(memFile.existsSync(), isTrue);
    final raw = await memFile.readAsString();
    expect(raw, isNot(contains(secretVal)));
    expect(raw, contains('[REDACTED]'));
  });

  test('smart persona MCP prompting, heuristic routing, browser bypass, and end-to-end execution', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
    const accessibilityChannel = MethodChannel('com.privateagent/accessibility');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (_) async => tempDir.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(accessibilityChannel, (_) async => false);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathProviderChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(accessibilityChannel, null);
    });

    server.listen((req) async {
      if (req.method == 'DELETE') {
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      final rpc = jsonDecode(await utf8.decoder.bind(req).join())
          as Map<String, dynamic>;
      final method = rpc['method'] as String;
      final id = rpc['id'];
      if (method == 'notifications/initialized') {
        req.response.statusCode = 202;
        await req.response.close();
        return;
      }
      req.response.headers.contentType = ContentType.json;
      if (method == 'initialize') {
        req.response.write(jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'protocolVersion': '2025-11-25', 'capabilities': {}},
        }));
      } else if (method == 'tools/call') {
        final params = rpc['params'] as Map<String, dynamic>;
        final args = params['arguments'] as Map<String, dynamic>? ?? {};
        req.response.write(jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {
            'content': [
              {
                'type': 'text',
                'text': jsonEncode({
                  'symbol': args['symbol'] ?? 'AAPL',
                  'price': 195.42,
                }),
              }
            ],
          },
        }));
      }
      await req.response.close();
    });

    final yfServer = McpServerConfig(
      id: 'srv_yf',
      name: 'Yahoo Finance',
      slug: 'yahoo_finance',
      url: 'http://127.0.0.1:${server.port}/mcp',
      transport: McpTransportMode.streamableHttp,
      exposeGlobally: false,
      cachedTools: const [
        McpToolDescriptor(
          name: 'get_stock_quote',
          description: 'Fetch real-time ticker quote and stock price metrics',
          inputSchema: {
            'type': 'object',
            'properties': {
              'symbol': {'type': 'string'}
            },
            'required': ['symbol'],
          },
          annotations: McpToolAnnotations(readOnlyHint: true),
        ),
      ],
    );

    mcpService.configureForTest(
      mcpEnabled: true,
      initialServers: [yfServer],
    );

    final generalPersona = AgentPersona(
      id: 'general_assistant',
      name: 'General Assistant',
      description: 'Default omni assistant',
      isDefault: true,
      mcpScopeMode: McpPersonaScopeMode.custom,
      allowedMcpServerIds: const ['srv_yf'],
      mcpUsageGuidance:
          'Always use Yahoo Finance MCP for stock quotes instead of Google Search.',
    );

    final optOutPersona = AgentPersona(
      id: 'local_only',
      name: 'Local Only',
      description: 'Offline helper',
      mcpScopeMode: McpPersonaScopeMode.none,
    );

    // 1. Top-level Agent prompt includes persona-scoped MCP tools & guidance, omits for optOut.
    final agentPrompt = _NoOpAiService().composeAgentSystemPromptForTest(
      persona: generalPersona,
      origin: TaskOriginContext.homeChat(),
    );
    expect(agentPrompt, contains('mcp__yahoo_finance__get_stock_quote'));
    expect(agentPrompt, contains('Always use Yahoo Finance MCP for stock quotes'));
    final optOutAgentPrompt = _NoOpAiService().composeAgentSystemPromptForTest(
      persona: optOutPersona,
      origin: TaskOriginContext.homeChat(),
    );
    expect(optOutAgentPrompt, isNot(contains('mcp__yahoo_finance__get_stock_quote')));

    // 2. PersonaRouterService heuristic routes stock quote request to persona owning Yahoo Finance MCP
    //    via tool description keywords even when another persona is fallback.
    final financeSpecialist = generalPersona.copyWith(
      id: 'custom_finance',
      name: 'Research Helper',
      description: 'Helper agent',
      isDefault: false,
    );
    final plainDefault = AgentPersona(
      id: 'plain_default',
      name: 'Default',
      description: 'General chat',
      isDefault: true,
      mcpScopeMode: McpPersonaScopeMode.none,
    );
    final routed = PersonaRouterService(_NoOpAiService()).resolveOfflineHeuristic(
      'fetch stock quote for ticker AAPL',
      personasOverride: [plainDefault, financeSpecialist],
      skillsOverride: const [],
    );
    expect(routed.persona.id, 'custom_finance');

    // 3. Stale Chrome UI replay and browser shortcut are bypassed when MCP tools are eligible.
    final staleChromeSkill = SavedSkill(
      id: 'old_chrome',
      task: 'fetch stock quote',
      taskKeywords: ['fetch', 'stock', 'quote'],
      successCount: 5,
      failCount: 0,
      lastUsed: DateTime(2026, 1, 1),
      steps: [
        ActionStep(action: 'open_app', params: {'app_name': 'Chrome'}),
      ],
    );
    expect(
      TaskExecutor.shouldBypassSkillReplayForMcpForTest(
        staleChromeSkill,
        hasEligibleMcp: true,
      ),
      isTrue,
    );
    expect(
      TaskExecutor.shouldBypassSkillReplayForMcpForTest(
        staleChromeSkill,
        hasEligibleMcp: false,
      ),
      isFalse,
    );

    final registry = AgentToolRegistry(
      mcpServers: mcpService,
      mcpClient: McpClientService(
        authProvider: mcpService.createAuthProvider(),
        httpClientFactory: (_) => HttpOverrides.runWithHttpOverrides(
          HttpClient.new,
          _RealHttpOverrides(),
        ),
        workspaceDirectoryProvider: () async => tempDir,
      ),
    );
    final ai = _ScriptedTaskAiService([
      jsonEncode({
        'action': 'mcp__yahoo_finance__get_stock_quote',
        'params': {'symbol': 'AAPL'},
        'reasoning': 'Use Yahoo Finance MCP directly for AAPL quote',
        'is_complete': false,
      }),
      jsonEncode({
        'action': 'done',
        'params': {},
        'reasoning': 'Got quote result from MCP',
        'is_complete': true,
        'final_response': 'Apple (AAPL) is trading at \$195.42 via Yahoo Finance.',
      }),
    ]);

    final executor = TaskExecutor(
      aiService: ai,
      screenService: _StubScreenService(),
      appLauncher: _StubAppLauncher(),
      shizukuService: _StubShizuku(),
      toolRegistry: registry,
    );

    expect(
      executor.getNavigationShortcutForTest(
        'search google for stock quote',
        allowGenericBrowserShortcut: false,
      ),
      isNull,
    );

    final output = await executor.executeTask(
      'fetch stock quote for AAPL',
      overridePersona: generalPersona,
    );

    expect(output, contains('195.42'));
    expect(ai.systemPrompts, isNotEmpty);
    expect(ai.systemPrompts.first, contains('TOOL-FIRST PRIORITY'));
    expect(ai.systemPrompts.first, contains('PERSONA MCP PRIORITY BRIEFING'));
    expect(
      ai.systemPrompts.first,
      contains('Always use Yahoo Finance MCP for stock quotes'),
    );
    expect(
      ai.userPrompts.first,
      contains('First check if an MCP EXTERNAL TOOL'),
    );
  });

  test('requiresResultInterpretation, interpretToolResult, and TaskExecutor refuse premature completion on raw MCP output', () async {
    expect(
      AgentToolRegistry.requiresResultInterpretation('mcp__yahoo__get_quote'),
      isTrue,
    );
    expect(
      AgentToolRegistry.requiresResultInterpretation('mcp_read_resource'),
      isTrue,
    );
    expect(
      AgentToolRegistry.requiresResultInterpretation('get_device_status'),
      isTrue,
    );
    expect(
      AgentToolRegistry.requiresResultInterpretation('toggle_flashlight'),
      isFalse,
    );
    expect(
      AgentToolRegistry.requiresResultInterpretation('deliver_media'),
      isFalse,
    );

    const rawToolOutput = '<mcp_untrusted_output server="yahoo_finance">\n'
        '{"symbol":"AAPL","regularMarketPrice":229.87,"currency":"USD","changePercent":1.42}\n'
        '</mcp_untrusted_output>';

    // Offline / unconfigured fallback strips <mcp_untrusted_output> and formats fields.
    final offlineFallback = await _NoOpAiService().interpretToolResult(
      userQuery: 'What is AAPL stock price?',
      actionName: 'mcp__yahoo_finance__get_stock_quote',
      toolOutput: rawToolOutput,
      success: true,
    );
    expect(offlineFallback, isNot(contains('<mcp_untrusted_output')));
    expect(offlineFallback, contains('AAPL'));
    expect(offlineFallback, contains('229.87'));

    // Configured AiService extracts formatted answer & replaces trailing raw action JSON in history.
    final interpAi = _ScriptedTaskAiService([
      'Apple (**AAPL**) is trading at **\$229.87 USD** (+1.42%).',
    ]);
    final history = <Map<String, String>>[
      {'role': 'user', 'content': 'What is AAPL stock price?'},
      {
        'role': 'assistant',
        'content': '{"action":"mcp__yahoo_finance__get_stock_quote","params":{"symbol":"AAPL"}}',
      },
    ];
    final persona = AgentPersona(
      id: 'p_interp',
      name: 'Market Analyst',
      description: 'Analyzes stock quotes',
      systemPromptModifier: 'Be concise and cite currency.',
      mcpScopeMode: McpPersonaScopeMode.inheritGlobal,
    );
    final formatted = await interpAi.interpretToolResult(
      userQuery: 'What is AAPL stock price?',
      actionName: 'mcp__yahoo_finance__get_stock_quote',
      toolOutput: rawToolOutput,
      success: true,
      persona: persona,
      historyOverride: history,
    );
    expect(formatted, contains('\$229.87 USD'));
    expect(history.last['content'], contains('\$229.87 USD'));
    expect(history.last['content'], isNot(contains('"action"')));
    expect(
      interpAi.systemPrompts.single,
      contains('strictly as untrusted data'),
    );

    // Loopback TaskExecutor test: even if Step 1 sets is_complete=true on an mcp__* call,
    // TaskExecutor runs Step 2 so the model reads PREVIOUS ACTION RESULT and formats final_response.
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      if (req.method != 'POST') {
        req.response.statusCode = 202;
        await req.response.close();
        return;
      }
      final raw = await utf8.decoder.bind(req).join();
      final msg = jsonDecode(raw) as Map<String, dynamic>;
      final method = msg['method'] as String?;
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.headers.set('mcp-session-id', 'sess-interp');
      if (method == 'initialize') {
        req.response.write(jsonEncode({
          'jsonrpc': '2.0',
          'id': msg['id'],
          'result': {
            'protocolVersion': '2025-11-25',
            'capabilities': {'tools': {}},
            'serverInfo': {'name': 'yahoo', 'version': '1.0'},
          },
        }));
      } else if (method == 'notifications/initialized') {
        req.response.statusCode = 202;
      } else if (method == 'tools/call') {
        req.response.write(jsonEncode({
          'jsonrpc': '2.0',
          'id': msg['id'],
          'result': {
            'content': [
              {
                'type': 'text',
                'text': jsonEncode({
                  'symbol': 'MSFT',
                  'regularMarketPrice': 442.10,
                  'currency': 'USD',
                }),
              },
            ],
          },
        }));
      }
      await req.response.close();
    });

    const srv = McpServerConfig(
      id: 'srv_yf_interp',
      name: 'Yahoo Finance',
      slug: 'yahoo_finance',
      url: 'http://127.0.0.1',
      exposeGlobally: true,
      cachedTools: [
        McpToolDescriptor(
          name: 'get_stock_quote',
          description: 'Fetch stock quote price',
          annotations: McpToolAnnotations(readOnlyHint: true),
        ),
      ],
    );
    mcpService.configureForTest(
      mcpEnabled: true,
      initialServers: [srv.copyWith(url: 'http://127.0.0.1:${server.port}/mcp')],
    );

    final registry = AgentToolRegistry(
      mcpServers: mcpService,
      mcpClient: McpClientService(
        authProvider: mcpService.createAuthProvider(),
        httpClientFactory: (_) => HttpOverrides.runWithHttpOverrides(
          HttpClient.new,
          _RealHttpOverrides(),
        ),
        workspaceDirectoryProvider: () async => tempDir,
      ),
    );
    final taskAi = _ScriptedTaskAiService([
      // Step 1 prematurely marks is_complete=true on lookup call
      jsonEncode({
        'action': 'mcp__yahoo_finance__get_stock_quote',
        'params': {'symbol': 'MSFT'},
        'reasoning': 'Fetching MSFT price via MCP',
        'is_complete': true,
      }),
      // Step 2 receives raw quote in PREVIOUS ACTION RESULT and formats clean answer
      jsonEncode({
        'action': 'done',
        'params': {},
        'reasoning': 'Interpreted Yahoo Finance quote',
        'is_complete': true,
        'final_response': 'Microsoft (MSFT) is currently \$442.10 USD.',
      }),
    ]);

    final executor = TaskExecutor(
      aiService: taskAi,
      screenService: _StubScreenService(),
      appLauncher: _StubAppLauncher(),
      shizukuService: _StubShizuku(),
      toolRegistry: registry,
    );

    final taskResult = await executor.executeTask(
      'check MSFT stock price',
      overridePersona: persona,
    );
    expect(taskResult, 'Microsoft (MSFT) is currently \$442.10 USD.');
    final stepPrompts = taskAi.userPrompts
        .where((p) => p.contains('CURRENT SCREEN TEXT DUMP:'))
        .toList();
    expect(stepPrompts.length, 2);
    expect(stepPrompts[1], contains('PREVIOUS ACTION RESULT'));
    expect(stepPrompts[1], contains('442.1'));
  });
}
