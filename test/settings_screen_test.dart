import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:private_agent/models/agent_persona.dart';
import 'package:private_agent/models/custom_skill.dart';
import 'package:private_agent/screens/settings_screen.dart';
import 'package:private_agent/services/action_handler.dart';
import 'package:private_agent/services/ai_service.dart';
import 'package:private_agent/services/custom_skill_service.dart';
import 'package:private_agent/services/device_tools_service.dart';
import 'package:private_agent/services/hardware_settings_service.dart';
import 'package:private_agent/services/hitl_settings_service.dart';
import 'package:private_agent/services/persona_service.dart';
import 'package:private_agent/services/snapshot_settings_service.dart';
import 'package:private_agent/services/task_snapshot_service.dart';
import 'package:private_agent/services/telegram_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accessibilityChannel = MethodChannel('com.privateagent/accessibility');
  const permissionsChannel = MethodChannel(
    'flutter.baseflow.com/permissions/methods',
  );

  late int isServiceRunningCalls;
  late bool accessibilityEnabledResponse;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    isServiceRunningCalls = 0;
    accessibilityEnabledResponse = true;

    CustomSkillService().configureForTest(
      initialSkills: [
        CustomSkill(
          id: 'skill_test',
          name: 'Test Skill',
          description: 'Sample skill for settings test',
        ),
      ],
      skipDiskIo: true,
    );

    PersonaService().configureForTest(
      initialPersonas: [
        AgentPersona(
          id: 'general_assistant',
          name: 'General Assistant',
          description: 'Default omni persona',
          isDefault: true,
        ),
      ],
      activePersonaId: 'general_assistant',
      skipDiskIo: true,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(accessibilityChannel, (MethodCall call) async {
      switch (call.method) {
        case 'isServiceRunning':
          isServiceRunningCalls++;
          return accessibilityEnabledResponse;
        case 'isIgnoringBatteryOptimizations':
        case 'canScheduleExactAlarms':
        case 'canUseFullScreenIntent':
        case 'logToNative':
          return true;
        case 'checkOverlayPermission':
        case 'isNotificationAccessEnabled':
          return false;
        case 'checkNativePermissions':
          return <String, bool>{
            'android.permission.RECEIVE_SMS': false,
            'android.permission.READ_CALL_LOG': false,
          };
        default:
          return null;
      }
    });

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionsChannel, (MethodCall call) async {
      if (call.method == 'checkPermissionStatus') {
        return 0;
      }
      return null;
    });
  });

  tearDown(() {
    DeviceToolsService().configureForTest(handler: null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(accessibilityChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionsChannel, null);
  });

  Widget buildTestSettingsScreen({AiService? aiService}) {
    final effectiveAi = aiService ?? AiService();
    final actionHandler = ActionHandler();
    final telegramService = TelegramService(actionHandler, effectiveAi);
    return MaterialApp(
      home: SettingsScreen(
        aiService: effectiveAi,
        shizukuService: actionHandler.shizuku,
        screenAutomationService: actionHandler.screenAutomation,
        telegramService: telegramService,
      ),
    );
  }

  group('SettingsScreen scroll behavior', () {
    testWidgets(
      'scrolls cleanly to the bottom and back to the top without sticking or bouncing back',
      (WidgetTester tester) async {
        await tester.pumpWidget(buildTestSettingsScreen());
        await tester.pumpAndSettle();

        expect(find.byType(SingleChildScrollView), findsOneWidget);
        expect(find.byType(ListView), findsNothing);
        expect(find.text('Appearance').hitTestable(), findsOneWidget);

        final scrollViewFinder = find.byType(SingleChildScrollView);
        final scrollView = tester.widget<SingleChildScrollView>(scrollViewFinder);
        final controller = scrollView.controller!;

        expect(controller.position.pixels, 0.0);
        expect(controller.position.maxScrollExtent, greaterThan(1500.0));

        // Scroll all the way down to the bottom.
        final maxExtent = controller.position.maxScrollExtent;
        for (var i = 0;
            i < 25 && controller.position.pixels < maxExtent;
            i++) {
          await tester.drag(scrollViewFinder, const Offset(0, -500));
          await tester.pumpAndSettle();
        }

        expect(controller.position.pixels, closeTo(maxExtent, 0.5));
        expect(find.text('About, Docs & Credits').hitTestable(), findsOneWidget);
        expect(find.text('Releases & Updates').hitTestable(), findsOneWidget);
        expect(find.text('Source Repository').hitTestable(), findsOneWidget);
        expect(find.textContaining('YouTube'), findsNothing);

        // Extra downward drag at the bottom should stay clamped without trapping upward drags.
        await tester.drag(scrollViewFinder, const Offset(0, -300));
        await tester.pumpAndSettle();
        expect(controller.position.pixels, closeTo(maxExtent, 0.5));

        // Now scroll up: the very first upward drag must immediately decrease pixels
        // and must not bounce back to maxScrollExtent.
        await tester.drag(scrollViewFinder, const Offset(0, 350));
        await tester.pumpAndSettle();
        expect(controller.position.pixels, lessThan(maxExtent - 200.0));

        // Continue scrolling all the way back up to the top.
        for (var i = 0; i < 25 && controller.position.pixels > 0.0; i++) {
          await tester.drag(scrollViewFinder, const Offset(0, 500));
          await tester.pumpAndSettle();
        }

        expect(controller.position.pixels, closeTo(0.0, 0.5));
        expect(find.text('Appearance').hitTestable(), findsOneWidget);
        expect(isServiceRunningCalls, 1);
      },
    );

    testWidgets(
      'displays cached accessibility status without re-querying during scroll',
      (WidgetTester tester) async {
        accessibilityEnabledResponse = false;

        await tester.pumpWidget(buildTestSettingsScreen());
        await tester.pumpAndSettle();

        final scrollViewFinder = find.byType(SingleChildScrollView);
        final scrollView = tester.widget<SingleChildScrollView>(scrollViewFinder);
        final controller = scrollView.controller!;

        for (var i = 0;
            i < 20 &&
                find.text('Open Accessibility Settings').hitTestable().evaluate().isEmpty &&
                controller.position.pixels < controller.position.maxScrollExtent;
            i++) {
          await tester.drag(scrollViewFinder, const Offset(0, -300));
          await tester.pumpAndSettle();
        }

        expect(find.text('Screen Control is disabled').hitTestable(), findsOneWidget);
        expect(find.text('Open Accessibility Settings').hitTestable(), findsOneWidget);
        expect(isServiceRunningCalls, 1);
      },
    );

    testWidgets(
      'displays and persists HITL response timeout and screenshot privacy toggle',
      (WidgetTester tester) async {
        HitlSettingsService().configureForTest(
          timeoutMinutes: 10,
          allowScreenshots: true,
        );

        await tester.pumpWidget(buildTestSettingsScreen());
        await tester.pumpAndSettle();

        final scrollViewFinder = find.byType(SingleChildScrollView);
        final scrollView =
            tester.widget<SingleChildScrollView>(scrollViewFinder);
        final controller = scrollView.controller!;

        for (var i = 0;
            i < 20 &&
                find.text('Allow HITL Screenshots')
                    .hitTestable()
                    .evaluate()
                    .isEmpty &&
                controller.position.pixels < controller.position.maxScrollExtent;
            i++) {
          await tester.drag(scrollViewFinder, const Offset(0, -350));
          await tester.pumpAndSettle();
        }

        expect(
          find.text('HITL Response Timeout (ask_human)').hitTestable(),
          findsOneWidget,
        );
        final screenshotSwitch = find.text('Allow HITL Screenshots');
        expect(screenshotSwitch.hitTestable(), findsOneWidget);

        await tester.tap(screenshotSwitch);
        await tester.pumpAndSettle();

        expect(HitlSettingsService().allowScreenshots, isFalse);
      },
    );

    testWidgets(
      'displays Device Access & Storage (SAF) card and persists background camera toggle without nested ListView',
      (WidgetTester tester) async {
        HardwareSettingsService().configureForTest(
          allowBackgroundCamera: true,
          allowBackgroundMic: true,
          allowBackgroundLocation: true,
          skipDiskIo: true,
        );
        DeviceToolsService().configureForTest(
          handler: (method, args) async {
            if (method == 'getSafFolders') {
              return [
                {
                  'id': 'tree_notes',
                  'alias': 'notes',
                  'name': 'NotesFolder',
                  'canWrite': true,
                  'uri': 'content://tree/notes',
                },
              ];
            }
            if (method == 'isNotificationPolicyAccessGranted') {
              return true;
            }
            return {'success': true};
          },
        );

        await tester.pumpWidget(buildTestSettingsScreen());
        await tester.pumpAndSettle();

        expect(find.byType(ListView), findsNothing);
        final scrollViewFinder = find.byType(SingleChildScrollView);
        final scrollView =
            tester.widget<SingleChildScrollView>(scrollViewFinder);
        final controller = scrollView.controller!;

        for (var i = 0;
            i < 25 &&
                find.text('Allow Camera in Background Tasks')
                    .hitTestable()
                    .evaluate()
                    .isEmpty &&
                controller.position.pixels < controller.position.maxScrollExtent;
            i++) {
          await tester.drag(scrollViewFinder, const Offset(0, -350));
          await tester.pumpAndSettle();
        }

        expect(find.text('Device Access & Storage (SAF)'), findsOneWidget);
        expect(find.text('Approved SAF Folders'), findsOneWidget);
        expect(find.textContaining('NotesFolder'), findsOneWidget);

        final bgCameraSwitch = find.text('Allow Camera in Background Tasks');
        expect(bgCameraSwitch.hitTestable(), findsOneWidget);

        await tester.tap(bgCameraSwitch);
        await tester.pumpAndSettle();

        expect(HardwareSettingsService().allowBackgroundCamera, isFalse);
      },
    );

    testWidgets(
      'Visual Step Snapshots card renders without ListView, toggles mode, and confirms clear',
      (tester) async {
        SnapshotSettingsService().configureForTest(
          captureMode: SnapshotCaptureMode.off,
          retentionDays: 7,
          maxMb: 50,
          skipDiskIo: false,
        );
        TaskSnapshotService().configureForTest(skipDiskIo: true);

        await tester.pumpWidget(buildTestSettingsScreen());
        await tester.pumpAndSettle();

        expect(find.byType(ListView), findsNothing);
        final scrollViewFinder = find.byType(SingleChildScrollView);
        final scrollView =
            tester.widget<SingleChildScrollView>(scrollViewFinder);
        final controller = scrollView.controller!;

        for (var i = 0;
            i < 30 &&
                find.text('Fail & HITL').hitTestable().evaluate().isEmpty &&
                controller.position.pixels < controller.position.maxScrollExtent;
            i++) {
          await tester.drag(scrollViewFinder, const Offset(0, -350));
          await tester.pumpAndSettle();
        }

        expect(find.byType(ListView), findsNothing);
        expect(find.text('Visual Step Snapshots'), findsOneWidget);
        expect(find.text('Fail & HITL').hitTestable(), findsOneWidget);

        await tester.tap(find.text('Fail & HITL'));
        await tester.pumpAndSettle();
        expect(
          SnapshotSettingsService().captureMode,
          SnapshotCaptureMode.failuresAndHitl,
        );

        for (var i = 0;
            i < 10 &&
                find.text('Clear Snapshots').hitTestable().evaluate().isEmpty &&
                controller.position.pixels < controller.position.maxScrollExtent;
            i++) {
          await tester.drag(scrollViewFinder, const Offset(0, -250));
          await tester.pumpAndSettle();
        }

        await tester.tap(find.text('Clear Snapshots'));
        await tester.pumpAndSettle();
        expect(find.text('Clear Visual Snapshots'), findsOneWidget);
        await tester.tap(find.text('Clear'));
        await tester.pumpAndSettle();
        expect(find.text('Visual step snapshots cleared.'), findsOneWidget);
      },
    );

    testWidgets(
      'OpenRouter preset, Max Output Tokens label, and blank-key Fetch flow work without ListView in Settings body',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'api_key': '',
          'api_base_url': 'https://api.deepseek.com',
          'api_model': 'deepseek-chat',
        });

        late Uri capturedUri;
        late Map<String, String> capturedHeaders;
        final aiService = AiService(
          httpClientFactory: () => MockClient((request) async {
            capturedUri = request.url;
            capturedHeaders = request.headers;
            return http.Response(
              jsonEncode({
                'data': [
                  {
                    'id': 'openrouter/auto',
                    'name': 'Auto Router',
                    'context_length': 2000000,
                    'pricing': {'prompt': '-1', 'completion': '-1'},
                    'supported_parameters': ['tools'],
                  },
                  {
                    'id': 'openrouter/free',
                    'name': 'Free Router',
                    'context_length': 200000,
                    'pricing': {'prompt': '0', 'completion': '0'},
                    'supported_parameters': ['tools'],
                  },
                  {
                    'id': 'anthropic/claude-sonnet-4',
                    'name': 'Claude Sonnet 4',
                    'context_length': 200000,
                    'pricing': {'prompt': '0.000003', 'completion': '0.000015'},
                    'supported_parameters': ['reasoning'],
                  },
                  {
                    'id': 'deepseek/deepseek-r1:free',
                    'name': 'DeepSeek R1 Free',
                    'context_length': 163840,
                    'pricing': {'prompt': '0', 'completion': '0'},
                    'supported_parameters': ['reasoning'],
                  },
                ],
              }),
              200,
            );
          }),
        );

        await tester.pumpWidget(buildTestSettingsScreen(aiService: aiService));
        await tester.pumpAndSettle();

        expect(find.byType(ListView), findsNothing);
        expect(find.text('Max Output Tokens'), findsOneWidget);

        final providerDropdown = find.byKey(
          const ValueKey('settings_ai_provider_dropdown'),
        );
        await tester.ensureVisible(providerDropdown);
        await tester.tap(providerDropdown);
        await tester.pumpAndSettle();
        await tester.tap(find.text('OpenRouter').last);
        await tester.pumpAndSettle();

        expect(
          find.textContaining('OpenRouter completions require an API key.'),
          findsOneWidget,
        );
        expect(find.text('openrouter/free'), findsWidgets);

        final fetchButton = find.widgetWithText(ElevatedButton, 'Fetch');
        await tester.ensureVisible(fetchButton);
        await tester.tap(fetchButton);
        await tester.pumpAndSettle();

        expect(
          capturedUri.toString(),
          'https://openrouter.ai/api/v1/models',
        );
        expect(capturedHeaders.containsKey('Authorization'), isFalse);

        expect(find.text('Select a Model'), findsOneWidget);
        expect(find.text('Auto Router'), findsOneWidget);
        expect(find.text('Free Router'), findsOneWidget);
        expect(find.text('Claude Sonnet 4'), findsOneWidget);
        expect(find.text('DeepSeek R1 Free'), findsOneWidget);

        await tester.tap(find.widgetWithText(FilterChip, 'Free'));
        await tester.pumpAndSettle();

        expect(find.text('Free Router'), findsOneWidget);
        expect(find.text('DeepSeek R1 Free'), findsOneWidget);
        expect(find.text('Auto Router'), findsNothing);
        expect(find.text('Claude Sonnet 4'), findsNothing);

        final searchField = find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.hintText == 'Search model name or ID...',
        );
        await tester.enterText(searchField, 'deepseek');
        await tester.pumpAndSettle();

        expect(find.text('DeepSeek R1 Free'), findsOneWidget);
        expect(find.text('Free Router'), findsNothing);

        await tester.tap(find.text('DeepSeek R1 Free'));
        await tester.pumpAndSettle();

        expect(find.text('Select a Model'), findsNothing);
        expect(find.byType(ListView), findsNothing);
        expect(find.text('deepseek/deepseek-r1:free'), findsWidgets);
      },
    );

    testWidgets(
      'AI Provider dropdown includes Ollama (Local) and persists/restores per-provider API keys',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'api_provider': 'nvidia',
          'api_key': 'nvapi-saved',
          'api_base_url': 'https://integrate.api.nvidia.com/v1',
          'api_model': 'z-ai/glm-5.2',
          'api_keys_by_provider': jsonEncode({
            'nvidia': 'nvapi-saved',
            'custom': 'sk-custom-saved',
          }),
        });

        final aiService = AiService();
        await aiService.init(forceReload: true);
        await tester.pumpWidget(buildTestSettingsScreen(aiService: aiService));
        await tester.pumpAndSettle();

        final providerDropdown = find.byKey(
          const ValueKey('settings_ai_provider_dropdown'),
        );
        TextField fieldWithLabel(String label) => tester.widget<TextField>(
          find.byWidgetPredicate(
            (w) => w is TextField && w.decoration?.labelText == label,
          ),
        );
        Finder finderWithLabel(String label) => find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.labelText == label,
        );

        Future<void> selectDropdownOption(String label) async {
          await tester.ensureVisible(providerDropdown);
          await tester.tap(providerDropdown);
          await tester.pumpAndSettle();
          await tester.tap(find.text(label).last);
          await tester.pumpAndSettle();
        }

        // Starts on NVIDIA with its saved key.
        expect(fieldWithLabel('API Key').controller?.text, 'nvapi-saved');

        // Verify both Ollama (Local) and Ollama Cloud are distinct options.
        await tester.ensureVisible(providerDropdown);
        await tester.tap(providerDropdown);
        await tester.pumpAndSettle();
        expect(find.text('Ollama (Local)'), findsOneWidget);
        expect(find.text('Ollama Cloud'), findsOneWidget);
        await tester.tap(find.text('OpenRouter').last);
        await tester.pumpAndSettle();

        // Switching to OpenRouter clears the field without deleting NVIDIA's key.
        expect(fieldWithLabel('API Key').controller?.text, '');
        await tester.enterText(finderWithLabel('API Key'), 'sk-or-entered');
        await tester.pumpAndSettle();
        expect(aiService.apiKeyForProvider('openrouter'), 'sk-or-entered');
        expect(aiService.apiKeyForProvider('nvidia'), 'nvapi-saved');

        // Switching back to NVIDIA restores NVIDIA's key.
        await selectDropdownOption('NVIDIA');
        expect(fieldWithLabel('API Key').controller?.text, 'nvapi-saved');

        // Editing Base URL switches dropdown to Custom without changing API Key
        // or clobbering the previously saved custom key.
        await tester.enterText(
          finderWithLabel('API Base URL'),
          'https://my-proxy.example.com/v1',
        );
        await tester.pumpAndSettle();
        expect(aiService.providerId, 'custom');
        expect(fieldWithLabel('API Key').controller?.text, 'nvapi-saved');
        expect(aiService.apiKeyForProvider('custom'), 'sk-custom-saved');
        expect(aiService.apiKeyForProvider('nvidia'), 'nvapi-saved');

        // Selecting Custom clears visible UI fields without deleting saved keys.
        await selectDropdownOption('Custom');
        expect(fieldWithLabel('API Key').controller?.text, '');
        expect(fieldWithLabel('API Base URL').controller?.text, '');
        expect(fieldWithLabel('Model').controller?.text, '');
        expect(aiService.apiKeyForProvider('custom'), 'sk-custom-saved');
        expect(aiService.apiKeyForProvider('nvidia'), 'nvapi-saved');
        expect(aiService.apiKeyForProvider('openrouter'), 'sk-or-entered');

        // Manually clearing OpenRouter's key removes it from storage.
        await selectDropdownOption('OpenRouter');
        expect(fieldWithLabel('API Key').controller?.text, 'sk-or-entered');
        await tester.enterText(finderWithLabel('API Key'), '');
        await tester.pumpAndSettle();
        expect(aiService.apiKeyForProvider('openrouter'), '');

        await selectDropdownOption('NVIDIA');
        expect(fieldWithLabel('API Key').controller?.text, 'nvapi-saved');
        await selectDropdownOption('OpenRouter');
        expect(fieldWithLabel('API Key').controller?.text, '');
      },
    );
  });
}
