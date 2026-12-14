import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:private_agent/models/agent_persona.dart';
import 'package:private_agent/models/agent_tool.dart';
import 'package:private_agent/models/custom_skill.dart';
import 'package:private_agent/models/mcp_server.dart';
import 'package:private_agent/services/agent_tool_registry.dart';
import 'package:private_agent/services/ai_service.dart';
import 'package:private_agent/services/mcp_auth_provider.dart';
import 'package:private_agent/services/mcp_client_service.dart';
import 'package:private_agent/services/mcp_server_service.dart';
import 'package:private_agent/services/persona_memory_service.dart';
import 'package:private_agent/services/task_history_logger.dart';
import 'package:private_agent/services/task_prompt_builder.dart';

class _NoOpAiService extends AiService {
  @override
  bool get isConfigured => false;
}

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
      httpClientFactory: (_) {
        final prev = HttpOverrides.global;
        HttpOverrides.global = null;
        try {
          return HttpClient();
        } finally {
          HttpOverrides.global = prev;
        }
      },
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
}
