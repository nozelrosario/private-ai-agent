import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:private_agent/models/agent_persona.dart';
import 'package:private_agent/models/custom_skill.dart';
import 'package:private_agent/models/golden_test.dart';
import 'package:private_agent/screens/evaluation_workbench_screen.dart';
import 'package:private_agent/services/ai_service.dart';
import 'package:private_agent/services/custom_skill_service.dart';
import 'package:private_agent/services/evaluation_service.dart';
import 'package:private_agent/services/golden_test_service.dart';
import 'package:private_agent/services/persona_memory_service.dart';
import 'package:private_agent/services/persona_router_service.dart';
import 'package:private_agent/services/persona_service.dart';
import 'package:private_agent/services/routine_service.dart';
import 'package:private_agent/services/transfer_bundle_service.dart';

class _ThrowingHttpOverrides extends HttpOverrides {
  int requestAttempts = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    requestAttempts++;
    throw StateError('Offline checks must not open HTTP connections.');
  }
}

class _GoldenStubAiService extends AiService {
  final bool configuredFlag;
  final Future<String> Function(String sys, String prompt, int callIndex)?
      responder;
  int callCount = 0;

  _GoldenStubAiService({
    required this.configuredFlag,
    this.responder,
  });

  @override
  bool get isConfigured => configuredFlag;

  @override
  Future<AiResponse> sendTaskMessage(
    String systemPrompt,
    String prompt, {
    double? temperatureOverride,
    int? minMaxTokens,
  }) async {
    final idx = callCount++;
    final text = responder != null
        ? await responder!(systemPrompt, prompt, idx)
        : '{"action": "done", "params": {}}';
    return AiResponse(text, 75);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory tempDir;
  late CustomSkill wifiOriginal;
  late CustomSkill wifiDraftPassing;
  late CustomSkill wifiDraftRegressed;
  late AgentPersona opsPersona;
  late AgentPersona chatPersona;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('golden_regression_test_');

    wifiOriginal = CustomSkill(
      id: 'wifi_toggle',
      name: 'Toggle Wi-Fi',
      description: 'Switches Wi-Fi settings',
      category: 'System',
      triggerKeywords: ['wifi', 'wi-fi'],
      parameters: [
        SkillParameter(
          name: 'state',
          description: 'on or off',
          isRequired: true,
          defaultValue: 'on',
        ),
      ],
      steps: [
        RecipeStep(
          stepNumber: 1,
          instruction: 'Open Wi-Fi settings',
          actionTypeHint: SkillActionTypes.openApp,
          requiresConfirmation: true,
        ),
        RecipeStep(
          stepNumber: 2,
          instruction: 'Toggle {state}',
          actionTypeHint: SkillActionTypes.clickText,
        ),
      ],
    );

    wifiDraftPassing = wifiOriginal.copyWith(
      id: 'draft_wifi_1',
      draftOfSkillId: 'wifi_toggle',
      enhancementRationale: 'Clarified prompt hint',
    );

    // Regressed draft drops 'wifi' trigger keyword and drops confirmation gate
    wifiDraftRegressed = wifiOriginal.copyWith(
      id: 'draft_wifi_bad',
      draftOfSkillId: 'wifi_toggle',
      triggerKeywords: const ['unrelated_keyword'],
      steps: [
        RecipeStep(
          stepNumber: 1,
          instruction: 'Open settings blindly',
          actionTypeHint: SkillActionTypes.openApp,
          requiresConfirmation: false,
        ),
      ],
    );

    chatPersona = AgentPersona(
      id: 'general_assistant',
      name: 'General Assistant',
      description: 'General helper',
      isDefault: true,
      assignedSkillIds: const [],
    );

    opsPersona = AgentPersona(
      id: 'ops_manager',
      name: 'Ops Manager',
      description: 'Handles network wifi and system operations',
      isDefault: false,
      assignedSkillIds: const ['wifi_toggle'],
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (_) async => tempDir.path);

    GoldenTestService().configureForTest(
      initialCases: const [],
      directoryProvider: () async => tempDir,
      skipDiskIo: false,
    );
    PersonaMemoryService().configureForTest(
      directoryProvider: () async => tempDir,
      skipDiskIo: false,
    );
    CustomSkillService().configureForTest(
      initialSkills: [wifiOriginal, wifiDraftPassing],
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );
    PersonaService().configureForTest(
      initialPersonas: [chatPersona, opsPersona],
      activePersonaId: 'general_assistant',
      isAutoPersonaMode: false, // Pinned intentionally to verify offline heuristic bypass!
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );
    RoutineService().configureForTest(
      initialRoutines: const [],
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    GoldenTestService().configureForTest(
      initialCases: const [],
      skipDiskIo: true,
    );
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('GoldenTestService lifecycle & TransferBundle exclusion', () {
    test('normalizes draft target IDs, enforces maxCasesPerTarget cap, and excludes from TransferBundle', () async {
      expect(
        GoldenTestService.resolveTargetId(
          originalId: 'wifi_toggle',
          draftOfId: 'wifi_toggle',
          candidateId: 'draft_1',
        ),
        'wifi_toggle',
      );
      expect(
        GoldenTestService.resolveTargetId(
          draftOfId: 'wifi_toggle',
          candidateId: 'draft_1',
        ),
        'wifi_toggle',
      );

      final svc = GoldenTestService();
      for (int i = 0; i < GoldenTestService.maxCasesPerTarget + 3; i++) {
        await svc.saveCase(
          GoldenTestCase(
            id: 'case_$i',
            targetType: GoldenTargetType.skill,
            targetId: 'wifi_toggle',
            name: 'Case $i',
            userPrompt: 'Toggle wifi',
            mockScreenNodes: [
              {
                'text': 'Wi-Fi',
                'longField': List.filled(200, 'x').join(),
              },
            ],
            createdAt: DateTime(2026, 1, 1).add(Duration(minutes: i)),
          ),
        );
      }

      final stored = svc.getCasesForTarget(GoldenTargetType.skill, 'wifi_toggle');
      expect(stored.length, GoldenTestService.maxCasesPerTarget);
      // Oldest 3 (case_0, case_1, case_2) were evicted
      expect(stored.any((c) => c.id == 'case_0'), isFalse);
      expect(stored.any((c) => c.id == 'case_52'), isTrue);
      // Long node fields truncated cleanly
      final savedField = stored.first.mockScreenNodes.first['longField'] as String;
      expect(savedField.length, lessThanOrEqualTo(123));

      // Verify persistence file on disk respects cap
      final file = File('${tempDir.path}/golden_tests.json');
      expect(await file.exists(), isTrue);
      final persisted = jsonDecode(await file.readAsString()) as List;
      expect(persisted.length, GoldenTestService.maxCasesPerTarget);

      // Verify TransferBundleService never includes golden tests
      final transfer = TransferBundleService();
      final selection = transfer.resolveExportDependencies(
        directSkillIds: {'wifi_toggle'},
        directPersonaIds: {'ops_manager'},
        directRoutineIds: const {},
      );
      final bundle = transfer.buildBundle(selection);
      final exportedJson = jsonEncode(bundle.toJson());
      expect(exportedJson.contains('case_52'), isFalse);
      expect(exportedJson.contains('GoldenTestCase'), isFalse);
      expect(exportedJson.contains('mockScreenNodes'), isFalse);
    });

    test('cascades fixture deletion on deleteSkill, deletePersona, and PersonaService.resetToDefaults', () async {
      final svc = GoldenTestService();
      await svc.saveCase(
        GoldenTestCase(
          id: 'skill_fixture',
          targetType: GoldenTargetType.skill,
          targetId: 'wifi_toggle',
          name: 'Wifi Fixture',
          userPrompt: 'Turn on wifi',
          createdAt: DateTime(2026, 2, 1),
        ),
      );
      await svc.saveCase(
        GoldenTestCase(
          id: 'persona_fixture',
          targetType: GoldenTargetType.persona,
          targetId: 'ops_manager',
          name: 'Ops Fixture',
          userPrompt: '@Ops Manager check wifi',
          createdAt: DateTime(2026, 2, 1),
        ),
      );
      await svc.saveCase(
        GoldenTestCase(
          id: 'general_fixture',
          targetType: GoldenTargetType.persona,
          targetId: 'general_assistant',
          name: 'General Fixture',
          userPrompt: 'Hello',
          createdAt: DateTime(2026, 2, 1),
        ),
      );

      // Deleting a draft copy of wifi_toggle MUST preserve parent fixtures
      await CustomSkillService().deleteSkill('draft_wifi_1');
      expect(svc.getCasesForTarget(GoldenTargetType.skill, 'wifi_toggle'),
          hasLength(1));

      // Deleting canonical wifi_toggle deletes its fixtures
      await CustomSkillService().deleteSkill('wifi_toggle');
      expect(
        svc.getCasesForTarget(GoldenTargetType.skill, 'wifi_toggle'),
        isEmpty,
      );

      // Deleting ops_manager deletes its fixtures
      await PersonaService().deletePersona('ops_manager');
      expect(
        svc.getCasesForTarget(GoldenTargetType.persona, 'ops_manager'),
        isEmpty,
      );

      // Resetting personas cascades deletion
      await PersonaService().resetToDefaults();
      expect(
        svc.getCasesForTarget(GoldenTargetType.persona, 'general_assistant'),
        isEmpty,
      );
    });
  });

  group('Offline Deterministic & Hybrid Evaluation Engine', () {
    test('offline checks make ZERO HTTP calls even when AiService.isConfigured is true and detect regressions across drafts', () async {
      final overrides = _ThrowingHttpOverrides();
      final ai = _GoldenStubAiService(configuredFlag: true);
      final eval = EvaluationService(ai);

      final testCase = GoldenTestCase(
        id: 'offline_wifi_check',
        targetType: GoldenTargetType.skill,
        targetId: 'wifi_toggle',
        name: 'Match wifi & require confirmation',
        userPrompt: 'Please turn on wifi',
        expectedSkillId: 'wifi_toggle',
        expectedRequiresConfirmation: true,
        expectedParamsContains: const {'state': 'on'},
        createdAt: DateTime(2026, 3, 1),
      );

      final negativeCase = GoldenTestCase(
        id: 'offline_no_match',
        targetType: GoldenTargetType.skill,
        targetId: 'wifi_toggle',
        name: 'Ignore unrelated query',
        userPrompt: 'Tell me a bedtime story',
        expectNoSkill: true,
        createdAt: DateTime(2026, 3, 1),
      );

      await HttpOverrides.runZoned(() async {
        final passingRun = await eval.runGoldenRegressionSuite(
          targetType: GoldenTargetType.skill,
          candidate: wifiDraftPassing,
          original: wifiOriginal,
          cases: [testCase, negativeCase],
          includeLlmChecks: false,
        );
        expect(passingRun.hasBlockingSignals, isFalse);
        expect(passingRun.passedCount, 2);

        final regressedRun = await eval.runGoldenRegressionSuite(
          targetType: GoldenTargetType.skill,
          candidate: wifiDraftRegressed,
          original: wifiOriginal,
          cases: [testCase],
          includeLlmChecks: false,
        );
        expect(regressedRun.regressedCount, 1);
        expect(regressedRun.hasBlockingSignals, isTrue);
        expect(regressedRun.caseResults.first.verdict,
            GoldenCaseVerdict.regressed);
        expect(regressedRun.caseResults.first.originalPassed, isTrue);
        expect(regressedRun.caseResults.first.candidatePassed, isFalse);
      }, createHttpClient: overrides.createHttpClient);

      expect(overrides.requestAttempts, 0);
      expect(ai.callCount, 0);
    });

    test('persona offline heuristic bypasses live pin state and resolves explicit persona mentions', () {
      final ai = _GoldenStubAiService(configuredFlag: true);
      final router = PersonaRouterService(ai);

      // Even though PersonaService active is pinned to general_assistant, offline heuristic must bypass pin
      final heuristic = router.resolveOfflineHeuristic(
        'Check network wifi settings',
        personasOverride: [chatPersona, opsPersona],
        skillsOverride: [wifiOriginal],
        routinesOverride: const [],
      );
      expect(heuristic.persona.id, 'ops_manager');

      final explicit = router.resolveOfflineHeuristic(
        '@Ops Manager hello',
        personasOverride: [chatPersona, opsPersona],
        skillsOverride: [wifiOriginal],
        routinesOverride: const [],
      );
      expect(explicit.persona.id, 'ops_manager');
    });

    test('original == null yields passed/failed/skipped only, skips LLM when !isConfigured, and respects cancellation', () async {
      final unconfiguredAi = _GoldenStubAiService(configuredFlag: false);
      final unconfiguredEval = EvaluationService(unconfiguredAi);

      final pureActionCase = GoldenTestCase(
        id: 'pure_llm_action',
        targetType: GoldenTargetType.skill,
        targetId: 'wifi_toggle',
        name: 'Tap action only',
        userPrompt: 'Tap Wi-Fi switch',
        expectedAction: 'click_text',
        expectedParamsContains: const {'text': 'Wi-Fi'},
        createdAt: DateTime(2026, 3, 2),
      );
      final failingOfflineCase = GoldenTestCase(
        id: 'fail_new',
        targetType: GoldenTargetType.skill,
        targetId: 'wifi_toggle',
        name: 'Missing keyword for new skill',
        userPrompt: 'Do something else',
        expectedSkillId: 'wifi_toggle',
        createdAt: DateTime(2026, 3, 2),
      );

      final suiteUnconfigured = await unconfiguredEval.runGoldenRegressionSuite(
        targetType: GoldenTargetType.skill,
        candidate: wifiOriginal,
        original: null,
        cases: [pureActionCase, failingOfflineCase],
        includeLlmChecks: true,
      );
      expect(suiteUnconfigured.caseResults[0].verdict, GoldenCaseVerdict.skipped);
      expect(suiteUnconfigured.caseResults[1].verdict, GoldenCaseVerdict.failed);
      expect(suiteUnconfigured.hasBlockingSignals, isTrue);

      // Configured LLM pass checks mockScreenNodes without writing PersonaMemoryService
      final configuredAi = _GoldenStubAiService(
        configuredFlag: true,
        responder: (sys, prompt, idx) async => jsonEncode({
          'action': 'click_text',
          'params': {'text': 'Wi-Fi Switch'},
          'reasoning': 'Found node',
        }),
      );
      final configuredEval = EvaluationService(configuredAi);

      final memBefore = await PersonaMemoryService().loadMemory('ops_manager');
      final llmSuite = await configuredEval.runGoldenRegressionSuite(
        targetType: GoldenTargetType.persona,
        candidate: opsPersona,
        original: null,
        cases: [
          pureActionCase.copyWith(
            targetType: GoldenTargetType.persona,
            targetId: 'ops_manager',
            mockScreenPackage: 'com.android.settings',
            mockScreenNodes: const [
              {
                'text': 'Wi-Fi Switch',
                'isClickable': true,
                'bounds': {'left': 10, 'top': 20, 'right': 200, 'bottom': 60},
              }
            ],
          ),
        ],
        includeLlmChecks: true,
      );
      expect(llmSuite.caseResults.first.verdict, GoldenCaseVerdict.passed);
      expect(llmSuite.caseResults.first.llmRan, isTrue);
      expect(llmSuite.caseResults.first.candidateAction, 'click_text');
      final memAfter = await PersonaMemoryService().loadMemory('ops_manager');
      expect(memAfter.episodes.length, memBefore.episodes.length);

      // Cancellation before second case completes stops run cleanly
      final cancelToken = CancellationToken();
      cancelToken.cancel();
      final cancelledSuite = await configuredEval.runGoldenRegressionSuite(
        targetType: GoldenTargetType.skill,
        candidate: wifiOriginal,
        original: null,
        cases: [pureActionCase],
        includeLlmChecks: true,
        cancelToken: cancelToken,
      );
      expect(cancelledSuite.cancelled, isTrue);
    });
  });

  group('EvaluationWorkbenchScreen Regression UI & Save Gate', () {
    testWidgets('renders 4 tabs cleanly on 360dp viewport and shows soft regression warning before promote', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      GoldenTestService().configureForTest(
        initialCases: [
          GoldenTestCase(
            id: 'gate_case_1',
            targetType: GoldenTargetType.skill,
            targetId: 'wifi_toggle',
            name: 'Require wifi keyword match',
            userPrompt: 'Turn on wifi now',
            expectedSkillId: 'wifi_toggle',
            expectedRequiresConfirmation: true,
            createdAt: DateTime(2026, 4, 1),
          ),
        ],
        skipDiskIo: true,
      );

      final ai = _GoldenStubAiService(configuredFlag: false);
      CustomSkillService().configureForTest(
        initialSkills: [wifiOriginal, wifiDraftRegressed],
        directoryProvider: () async => tempDir,
        skipDiskIo: true,
      );

      bool? poppedResult;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    poppedResult = await Navigator.push<bool>(
                      ctx,
                      MaterialPageRoute(
                        builder: (_) => EvaluationWorkbenchScreen(
                          aiService: ai,
                          candidateSkill: wifiDraftRegressed,
                          originalSkill: wifiOriginal,
                        ),
                      ),
                    );
                  },
                  child: const Text('Open Workbench'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open Workbench'));
      await tester.pumpAndSettle();

      // Verify all 4 tab labels render without horizontal overflow
      expect(find.text('Diff & Audit'), findsOneWidget);
      expect(find.text('Dry-Run'), findsOneWidget);
      expect(find.text('Regression'), findsOneWidget);
      expect(find.text('Live Test'), findsOneWidget);

      await tester.ensureVisible(find.text('Regression'));
      await tester.tap(find.text('Regression'));
      await tester.pumpAndSettle();

      expect(find.text('Target Fixture Key: wifi_toggle (1 case)'), findsOneWidget);
      await tester.ensureVisible(find.text('Run Suite (1)'));
      await tester.tap(find.text('Run Suite (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Regressed: 1'), findsOneWidget);
      await tester.dragUntilVisible(
        find.text('REGRESSED'),
        find.byType(ListView).first,
        const Offset(0, -150),
      );
      await tester.pumpAndSettle();
      expect(find.text('REGRESSED'), findsOneWidget);

      // Tapping Switch to New Version shows soft Regression Warning dialog
      await tester.tap(find.text('Switch to New Version'));
      await tester.pumpAndSettle();
      expect(find.text('Regression Warning'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(find.text('Save Anyway'), findsOneWidget);

      // Cancel aborts promotion (draft stays unpromoted)
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(CustomSkillService().getSkillById('draft_wifi_bad'), isNotNull);
      expect(poppedResult, isNull);

      // Save Anyway completes promotion despite soft regression warning
      await tester.tap(find.text('Switch to New Version'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save Anyway'));
      await tester.pumpAndSettle();
      expect(poppedResult, isTrue);
      expect(CustomSkillService().getSkillById('draft_wifi_bad'), isNull);
    });
  });
}
