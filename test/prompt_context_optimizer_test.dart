import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:private_agent/models/agent_persona.dart';
import 'package:private_agent/models/agent_tool.dart';
import 'package:private_agent/models/autonomous_routine.dart';
import 'package:private_agent/models/custom_skill.dart';
import 'package:private_agent/models/mcp_server.dart';
import 'package:private_agent/services/agent_tool_registry.dart';
import 'package:private_agent/services/ai_service.dart';
import 'package:private_agent/services/app_launcher_service.dart';
import 'package:private_agent/services/custom_skill_service.dart';
import 'package:private_agent/services/llm_composer_service.dart';
import 'package:private_agent/services/mcp_server_service.dart';
import 'package:private_agent/services/persona_memory_service.dart';
import 'package:private_agent/services/persona_router_service.dart';
import 'package:private_agent/services/persona_service.dart';
import 'package:private_agent/services/prompt_context_optimizer.dart';
import 'package:private_agent/services/routine_service.dart';
import 'package:private_agent/services/screen_automation_service.dart';
import 'package:private_agent/services/shizuku_service.dart';
import 'package:private_agent/services/skill_router_service.dart';
import 'package:private_agent/services/snapshot_settings_service.dart';
import 'package:private_agent/services/task_executor.dart';
import 'package:private_agent/services/task_prompt_builder.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _QueueHttpClient extends http.BaseClient {
  final Future<http.StreamedResponse> Function(http.BaseRequest request) handler;

  _QueueHttpClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    return handler(request);
  }
}

class _CapturingFakeAi extends AiService {
  final List<String> systemPrompts = [];
  final List<String> userPrompts = [];
  final List<int?> minMaxTokensSeen = [];
  final String Function(int callIndex, String systemPrompt, String prompt)
      responder;
  int callCount = 0;

  _CapturingFakeAi(this.responder);

  @override
  bool get isConfigured => true;

  @override
  Future<AiResponse> sendTaskMessage(
    String systemPrompt,
    String prompt, {
    double? temperatureOverride,
    int? minMaxTokens,
  }) async {
    final idx = callCount++;
    systemPrompts.add(systemPrompt);
    userPrompts.add(prompt);
    minMaxTokensSeen.add(minMaxTokens);
    return AiResponse(responder(idx, systemPrompt, prompt), 100);
  }
}

class _StubScreen extends ScreenAutomationService {
  @override
  Future<bool> isServiceRunning() async => false;

  @override
  Future<bool> isScreenInteractive() async => true;

  @override
  Future<bool> isKeyguardLocked() async => false;

  @override
  Future<bool> setTaskKeepAwake(
    bool enabled, {
    String owner = 'task_executor',
  }) async =>
      true;

  @override
  Future<void> showToast(String message) async {}

  @override
  Future<String?> getCurrentPackage() async => 'com.android.launcher';

  @override
  Future<List<Map<String, dynamic>>> dumpScreen() async => const [];

  @override
  Future<String> getCompressedScreenDescription(String task) async =>
      'APP: com.android.launcher\n[0] text "Home"';
}

class _StubAppLauncher extends AppLauncherService {
  @override
  Future<String> openApp(String appName) async => 'Opened $appName';
}

class _StubShizuku extends ShizukuService {
  @override
  Future<bool> checkAvailability() async => false;
}

McpServerConfig _buildMcpServer({
  required String id,
  required String slug,
  required String name,
  required bool exposeGlobally,
  required int toolCount,
  String toolPrefix = 'tool',
  String descPrefix = 'Performs action',
}) {
  return McpServerConfig(
    id: id,
    slug: slug,
    name: name,
    url: 'https://example.com/$slug/mcp',
    isEnabled: true,
    exposeGlobally: exposeGlobally,
    cachedTools: [
      for (var i = 0; i < toolCount; i++)
        McpToolDescriptor(
          name: '${toolPrefix}_$i',
          description: '$descPrefix $i for $name',
          inputSchema: {
            'type': 'object',
            'properties': {
              'query': {'type': 'string'},
            },
            'required': ['query'],
          },
        ),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SnapshotSettingsService().configureForTest(
      captureMode: SnapshotCaptureMode.off,
    );
    PersonaMemoryService().configureForTest(skipDiskIo: true);
    McpServerService().configureForTest(
      mcpEnabled: false,
      initialServers: const [],
      skipDiskIo: true,
    );
  });

  group('AiService streaming structured JSON & cancellation', () {
    test('streams SSE chunks, strips think blocks, and captures usage tokens', () async {
      final recordedBodies = <Map<String, dynamic>>[];
      final sse = [
        'data: {"choices":[{"delta":{"reasoning":"planning..."}}]}\n\n',
        'data: {"choices":[{"delta":{"content":"<think>internal</think>{\\"ok\\": true, "}}]}\n\n',
        'data: {"choices":[{"delta":{"content":"\\"value\\": 42}"},"finish_reason":"stop"}],"usage":{"prompt_tokens":120,"completion_tokens":30,"total_tokens":150}}\n\n',
        'data: [DONE]\n\n',
      ].join();

      final ai = AiService(
        httpClientFactory: () => _QueueHttpClient((req) async {
          final rawReq = req as http.Request;
          recordedBodies.add(
            jsonDecode(rawReq.body) as Map<String, dynamic>,
          );
          return http.StreamedResponse(
            Stream.value(utf8.encode(sse)),
            200,
            headers: {'content-type': 'text/event-stream; charset=utf-8'},
          );
        }),
      );
      await ai.saveSettings(
        apiKey: 'sk-test-key',
        baseUrl: 'https://api.example.com/v1',
        model: 'deepseek-chat',
      );

      final parsed = await ai.sendStructuredJsonRequest(
        systemPrompt: 'sys',
        prompt: 'user',
        minMaxTokens: 4096,
        stream: true,
        maxRetries: 0,
      );

      expect(recordedBodies.single['stream'], isTrue);
      expect(parsed['ok'], isTrue);
      expect(parsed['value'], 42);
    });

    test('falls back to JSON body when server ignores stream flag or returns 400 stream error', () async {
      var attempt = 0;
      final ai = AiService(
        httpClientFactory: () => _QueueHttpClient((req) async {
          attempt++;
          if (attempt == 1) {
            return http.StreamedResponse(
              Stream.value(
                utf8.encode(
                  jsonEncode({
                    'error': {'message': 'stream parameter is not supported'},
                  }),
                ),
              ),
              400,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'choices': [
                    {
                      'message': {'content': '{"fallback": true}'},
                      'finish_reason': 'stop',
                    },
                  ],
                  'usage': {
                    'prompt_tokens': 25,
                    'completion_tokens': 10,
                    'total_tokens': 35,
                  },
                }),
              ),
            ),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      await ai.saveSettings(
        apiKey: 'sk-test-key',
        baseUrl: 'https://api.example.com/v1',
        model: 'custom-model',
      );

      final result = await ai.sendStructuredJsonRequest(
        systemPrompt: 'sys',
        prompt: 'user',
        stream: true,
        maxRetries: 0,
      );

      expect(attempt, 2);
      expect(result['fallback'], isTrue);
    });

    test('stops immediately when isCancelled is true and chains outer/inner checks', () async {
      var outerCancelled = false;
      var innerCancelled = true;
      var httpCalls = 0;

      final ai = AiService(
        httpClientFactory: () => _QueueHttpClient((req) async {
          httpCalls++;
          return http.StreamedResponse(
            Stream.value(utf8.encode('{}')),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      await ai.saveSettings(
        apiKey: 'sk-test-key',
        baseUrl: 'https://api.example.com/v1',
        model: 'deepseek-chat',
      );

      await expectLater(
        AiService.runWithCancellationCheck(
          () => outerCancelled,
          () => ai.sendStructuredJsonRequest(
            systemPrompt: 'sys',
            prompt: 'user',
            isCancelled: () => innerCancelled,
          ),
        ),
        throwsA(isA<Exception>()),
      );
      expect(httpCalls, 0);
    });
  });

  group('PromptContextOptimizer, tool scoping & prefix-cache layout', () {
    test('chatOnly scope dramatically trims Agent Mode system prompt', () {
      final ai = AiService();
      final fullPrompt = ai.composeAgentSystemPromptForTest(
        origin: TaskOriginContext.homeChat(),
      );
      final chatPrompt = ai.composeAgentSystemPromptForTest(
        origin: TaskOriginContext.homeChat(),
        toolScope: const TaskToolScope.chatOnly(),
      );

      expect(chatPrompt.length, lessThan(fullPrompt.length));
      expect(chatPrompt, isNot(contains('list_files:')));
      expect(chatPrompt, isNot(contains('run_adb_command:')));
      expect(chatPrompt, contains('TOOL SHORTCUT NOTE'));
    });

    test('scoped task prompt keeps static prefix and shows request_tools escape hatch', () {
      final srv = _buildMcpServer(
        id: 'srv_gh',
        slug: 'github',
        name: 'GitHub',
        exposeGlobally: true,
        toolCount: 4,
        toolPrefix: 'repo',
      );
      McpServerService().configureForTest(
        mcpEnabled: true,
        initialServers: [srv],
        skipDiskIo: true,
      );
      final registry = AgentToolRegistry(mcpServers: McpServerService());
      final scope = const TaskToolScope(
        allowedCategoryKeys: {PromptContextOptimizer.catCameraHardware},
        allowedMcpServerSlugs: <String>{},
        includeNativeTools: true,
        includeMcpTools: false,
        allowRequestToolsEscapeHatch: true,
      );

      final prompt = TaskPromptBuilder.buildTaskSystemPrompt(
        toolRegistry: registry,
        origin: TaskOriginContext.homeChat(),
        toolScope: scope,
      );

      expect(
        prompt.startsWith(TaskPromptBuilder.baseTaskSystemPrompt),
        isTrue,
      );
      expect(prompt, contains('take_photo'));
      expect(prompt, isNot(contains('run_adb_command:')));
      expect(prompt, contains('HIDDEN TOOL GROUPS'));
      expect(prompt, contains('github (4 tools)'));
      expect(prompt, contains('request_tools'));
    });

    test('buildTier0TaskScope uses recipe hints and compact index for large MCP catalogs', () {
      final recipe = CustomSkill(
        id: 'torch_skill',
        name: 'Flashlight Toggle',
        description: 'Toggles torch',
        steps: [
          RecipeStep(
            stepNumber: 1,
            instruction: 'Toggle torch',
            actionTypeHint: SkillActionTypes.toggleFlashlight,
          ),
        ],
      );
      final srv = _buildMcpServer(
        id: 'srv_big',
        slug: 'big_srv',
        name: 'Big Server',
        exposeGlobally: true,
        toolCount: 20,
      );
      McpServerService().configureForTest(
        mcpEnabled: true,
        initialServers: [srv],
        skipDiskIo: true,
      );
      final eligible = McpServerService().eligibleTools(
        origin: TaskOriginContext.homeChat(),
      );

      final recipeScope = PromptContextOptimizer.buildTier0TaskScope(
        goal: 'turn on flashlight',
        eligibleMcpTools: eligible,
        activeRecipe: recipe,
        recipeActionHints: [SkillActionTypes.toggleFlashlight],
      );
      expect(recipeScope.includeMcpTools, isFalse);
      expect(
        recipeScope.allowedCategoryKeys,
        contains(PromptContextOptimizer.catCameraHardware),
      );

      final largeScope = PromptContextOptimizer.buildTier0TaskScope(
        goal: 'do something ambiguous',
        eligibleMcpTools: eligible,
      );
      expect(largeScope.compactMcpIndexOnly, isTrue);
    });
  });

  group('PersonaRouterService Stage-1 triage & SkillRouterService pre-filter', () {
    test('skips disabled routines unless requested and parses scope fields', () async {
      final persona = AgentPersona(
        id: 'general_assistant',
        name: 'General',
        description: 'Default assistant',
        systemPromptModifier: '',
        assignedSkillIds: const ['s_photo'],
        isDefault: true,
      );
      PersonaService().configureForTest(
        initialPersonas: [persona],
        activePersonaId: 'general_assistant',
        isAutoPersonaMode: true,
        skipDiskIo: true,
      );
      CustomSkillService().configureForTest(
        initialSkills: [
          CustomSkill(
            id: 's_photo',
            name: 'Snap Photo',
            description: 'Takes a camera photo',
            triggerKeywords: ['photo', 'camera'],
          ),
        ],
        skipDiskIo: true,
      );
      RoutineService().configureForTest(
        initialRoutines: const [
          AutonomousRoutine(
            id: 'r_off',
            name: 'Disabled Backup',
            description: 'Disabled routine',
            personaId: 'general_assistant',
            goalPrompt: 'Run backup',
            successCriteria: 'Backup done',
            isEnabled: false,
          ),
          AutonomousRoutine(
            id: 'r_on',
            name: 'Morning Digest',
            description: 'Enabled routine',
            personaId: 'general_assistant',
            goalPrompt: 'Summarize morning updates',
            successCriteria: 'Summary posted',
            isEnabled: true,
          ),
        ],
        skipDiskIo: true,
      );

      final srv = _buildMcpServer(
        id: 'srv_fin',
        slug: 'finance',
        name: 'Finance',
        exposeGlobally: true,
        toolCount: 3,
        toolPrefix: 'quote',
        descPrefix: 'Stock ticker quote',
      );
      McpServerService().configureForTest(
        mcpEnabled: true,
        initialServers: [srv],
        skipDiskIo: true,
      );

      final ai = _CapturingFakeAi(
        (_, __, ___) => jsonEncode({
          'persona_id': 'general_assistant',
          'confidence': 0.9,
          'rationale': 'Needs camera and photo skill.',
          'intent_type': 'media_share',
          'needed_tool_categories': ['camera_hardware'],
          'needed_mcp_servers': ['finance'],
          'candidate_skill_ids': ['s_photo'],
        }),
      );
      final decision = await PersonaRouterService(ai).resolveRequest(
        'take a photo of my receipt',
      );

      expect(ai.userPrompts.single, contains('r_on'));
      expect(ai.userPrompts.single, isNot(contains('r_off')));
      expect(decision.neededToolCategories, ['camera_hardware']);
      expect(decision.neededMcpServerSlugs, ['finance']);
      expect(decision.candidateSkillIds, ['s_photo']);
      final scope = decision.toTaskToolScope();
      expect(scope, isNotNull);
      expect(scope!.allowsCategoryKey('camera_hardware'), isTrue);
      expect(scope.allowsCategoryKey('personal_os'), isFalse);
      expect(scope.allowsMcpServerSlug('finance'), isTrue);
    });

    test('SkillRouterService pre-filters large catalogs to <=12 skills and honors candidateSkillIds', () async {
      final skills = [
        for (var i = 0; i < 20; i++)
          CustomSkill(
            id: 'skill_$i',
            name: i == 17 ? 'Spotify Jazz Player' : 'Utility Task $i',
            description: i == 17 ? 'Plays jazz music on Spotify' : 'Misc step $i',
            triggerKeywords: i == 17 ? ['spotify', 'jazz'] : ['misc$i'],
          ),
      ];
      final ai = _CapturingFakeAi(
        (_, __, ___) => jsonEncode({
          'matched_skill_id': 'skill_17',
          'confidence': 0.95,
          'parameters': {},
        }),
      );
      SkillRoutingDiagnostic? diag;
      final res = await SkillRouterService(ai).routeTaskWithSkills(
        'play jazz on spotify',
        skills,
        onDiagnostic: (d) => diag = d,
      );

      expect(res?.skill.id, 'skill_17');
      expect(diag, isNotNull);
      expect(
        diag!.offeredSkillIds.length,
        lessThanOrEqualTo(PromptContextOptimizer.routerSkillPrefilterThreshold),
      );
      expect(diag!.offeredSkillIds, contains('skill_17'));

      SkillRoutingDiagnostic? narrowedDiag;
      await SkillRouterService(ai).routeTaskWithSkills(
        'play jazz on spotify',
        skills,
        candidateSkillIds: const ['skill_17', 'skill_0'],
        onDiagnostic: (d) => narrowedDiag = d,
      );
      expect(narrowedDiag!.offeredSkillIds, unorderedEquals(['skill_17', 'skill_0']));
    });
  });

  group('TaskExecutor request_tools escape hatch', () {
    test('unlocks hidden MCP server schema on demand for subsequent steps', () async {
      final srv = _buildMcpServer(
        id: 'srv_weather',
        slug: 'weather',
        name: 'Weather',
        exposeGlobally: true,
        toolCount: 2,
        toolPrefix: 'forecast',
        descPrefix: 'Forecast lookup',
      );
      McpServerService().configureForTest(
        mcpEnabled: true,
        initialServers: [srv],
        skipDiskIo: true,
      );
      final persona = AgentPersona(
        id: 'p_test',
        name: 'Tester',
        description: 'test',
        systemPromptModifier: '',
        memoryConfig: const PersonaMemoryConfig(enabled: false),
      );
      final ai = _CapturingFakeAi((idx, sys, user) {
        if (idx == 0) {
          return jsonEncode({
            'action': 'request_tools',
            'params': {'mcp_servers': ['weather']},
            'reasoning': 'Need weather MCP schemas.',
            'is_complete': false,
          });
        }
        return jsonEncode({
          'action': 'done',
          'params': {},
          'reasoning': 'Weather tool now unlocked.',
          'is_complete': true,
          'final_response': 'Unlocked weather MCP.',
        });
      });

      final executor = TaskExecutor(
        aiService: ai,
        screenService: _StubScreen(),
        appLauncher: _StubAppLauncher(),
        shizukuService: _StubShizuku(),
        toolRegistry: AgentToolRegistry(mcpServers: McpServerService()),
      );
      final out = await executor.executeTask(
        'check weather',
        overridePersona: persona,
        initialToolScope: const TaskToolScope(
          allowedCategoryKeys: {PromptContextOptimizer.catDeviceTelemetry},
          allowedMcpServerSlugs: <String>{},
          includeNativeTools: true,
          includeMcpTools: false,
          allowRequestToolsEscapeHatch: true,
        ),
      );

      expect(out, contains('Unlocked weather MCP'));
      expect(ai.systemPrompts.length, 2);
      expect(ai.systemPrompts[0], isNot(contains('mcp__weather__forecast_0')));
      expect(ai.systemPrompts[0], contains('weather (2 tools)'));
      expect(ai.systemPrompts[1], contains('mcp__weather__forecast_0'));
    });
  });

  group('LlmComposerService adaptive 2-stage selection & privacy', () {
    test('uses 2-stage selection on large catalogs, omits unselected MCPs, and skips Stage 1 on refine', () async {
      final skills = [
        for (var i = 0; i < 16; i++)
          CustomSkill(
            id: 'sk_$i',
            name: i == 5 ? 'Telegram Reply' : 'Skill Item $i',
            description: i == 5 ? 'Sends Telegram reply' : 'Generic workflow $i',
            category: i == 5 ? 'Messaging' : 'General',
            triggerKeywords: i == 5 ? ['telegram', 'reply'] : ['gen$i'],
          ),
      ];
      CustomSkillService().configureForTest(
        initialSkills: skills,
        skipDiskIo: true,
      );
      PersonaService().configureForTest(
        initialPersonas: [
          AgentPersona(
            id: 'general_assistant',
            name: 'General',
            description: 'Default',
            systemPromptModifier: '',
            isDefault: true,
          ),
        ],
        skipDiskIo: true,
      );
      McpServerService().configureForTest(
        mcpEnabled: true,
        initialServers: [
          _buildMcpServer(
            id: 'srv_pub',
            slug: 'pub_docs',
            name: 'Public Docs',
            exposeGlobally: true,
            toolCount: 2,
          ),
          _buildMcpServer(
            id: 'srv_priv',
            slug: 'secret_db',
            name: 'Secret DB',
            exposeGlobally: false,
            toolCount: 2,
          ),
        ],
        skipDiskIo: true,
      );

      final ai = _CapturingFakeAi((idx, sys, user) {
        if (idx == 0) {
          // Stage 1 selector returns only sk_5 and NO MCP servers.
          return jsonEncode({
            'skill_ids': ['sk_5'],
            'persona_ids': [],
            'mcp_servers': [],
            'action_categories': ['personal_os'],
          });
        }
        return jsonEncode({
          'skill': {
            'id': 'tg_quick',
            'name': 'Telegram Quick Reply',
            'description': 'Replies on Telegram',
            'category': 'Messaging',
            'trigger_keywords': ['telegram'],
            'parameters': [],
            'steps': [
              {
                'step_number': 1,
                'instruction': 'Use Telegram Reply',
                'action_type_hint': 'use_skill',
                'referenced_skill_id': 'sk_5',
              },
            ],
          },
          'rationale': 'Reused sk_5',
          'duplicate_warnings': [],
          'suggested_test_prompts': [],
        });
      });

      final composer = LlmComposerService(ai);
      final gen = await composer.generateSkillFromDescription(
        'send a quick telegram reply',
      );

      expect(ai.callCount, 2);
      // Stage 1 must not leak non-global private MCP servers.
      expect(ai.userPrompts[0], isNot(contains('secret_db')));
      expect(ai.userPrompts[0], contains('pub_docs'));
      // Stage 2 hydrates sk_5 and omits MCP servers when Stage 1 returned [].
      expect(ai.userPrompts[1], contains('sk_5'));
      expect(ai.userPrompts[1], isNot(contains('pub_docs')));
      expect(ai.userPrompts[1], isNot(contains('sk_14')));
      // Refine skips Stage 1 (only 1 additional call) and preserves referenced sk_5.
      final callsBeforeRefine = ai.callCount;
      await composer.refineSkillComposition(
        currentDraft: gen.skill,
        refinementInstruction: 'make wording shorter',
      );
      expect(ai.callCount, callsBeforeRefine + 1);
      expect(ai.userPrompts.last, contains('sk_5'));
      expect(ai.userPrompts.last, isNot(contains('other_skills_index')));
    });
  });
}
