import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:private_agent/models/ai_model_info.dart';
import 'package:private_agent/screens/onboarding_screen.dart';
import 'package:private_agent/services/ai_service.dart';
import 'package:private_agent/widgets/model_lookup_sheet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accessibilityChannel = MethodChannel('com.privateagent/accessibility');
  const permissionsChannel = MethodChannel(
    'flutter.baseflow.com/permissions/methods',
  );
  const deviceToolsChannel = MethodChannel('com.privateagent/device_tools');

  void installChannelMocks() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    messenger.setMockMethodCallHandler(accessibilityChannel, (call) async {
      switch (call.method) {
        case 'isServiceRunning':
          return true;
        case 'isIgnoringBatteryOptimizations':
        case 'canScheduleExactAlarms':
        case 'isNotificationAccessEnabled':
          return true;
        default:
          return false;
      }
    });

    messenger.setMockMethodCallHandler(permissionsChannel, (call) async {
      if (call.method == 'checkPermissionStatus') {
        return 1;
      }
      if (call.method == 'requestPermissions') {
        final perms = call.arguments as List<dynamic>? ?? const [];
        return {for (final p in perms) p: 1};
      }
      return 1;
    });

    messenger.setMockMethodCallHandler(deviceToolsChannel, (call) async {
      if (call.method == 'isNotificationPolicyAccessGranted') {
        return true;
      }
      return null;
    });
  }

  void clearChannelMocks() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(accessibilityChannel, null);
    messenger.setMockMethodCallHandler(permissionsChannel, null);
    messenger.setMockMethodCallHandler(deviceToolsChannel, null);
  }

  group('ModelLookupSheet responsiveness & metadata UI', () {
    ModelCatalogResult buildSampleCatalog() {
      return const ModelCatalogResult(
        hasPricingMetadata: true,
        hasContextMetadata: true,
        hasReasoningMetadata: true,
        sourceEndpoint: '/models',
        models: [
          AiModelInfo(
            id: 'openrouter/free',
            name: 'Free Models Router',
            pricingTier: ModelPricingTier.free,
            promptPricePerMillion: 0,
            completionPricePerMillion: 0,
            contextLength: 200000,
            supportsReasoning: true,
          ),
          AiModelInfo(
            id: 'openrouter/auto',
            name: 'Auto Router',
            pricingTier: ModelPricingTier.dynamic,
            contextLength: 2000000,
          ),
          AiModelInfo(
            id: 'openai/gpt-4o-mini',
            name: 'GPT-4o Mini',
            pricingTier: ModelPricingTier.paid,
            promptPricePerMillion: 0.15,
            completionPricePerMillion: 0.6,
            contextLength: 128000,
          ),
        ],
      );
    }

    testWidgets(
      'fits 360x640 viewport with 260dp keyboard viewInsets across list and empty filter states without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        AiModelInfo? selected;
        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 640),
              viewInsets: EdgeInsets.only(bottom: 260),
            ),
            child: MaterialApp(
              home: Builder(
                builder: (context) => Scaffold(
                  body: Center(
                    child: ElevatedButton(
                      onPressed: () async {
                        selected = await ModelLookupSheet.show(
                          context,
                          catalog: buildSampleCatalog(),
                          currentModel: 'openrouter/free',
                          title: 'Select a Model',
                        );
                      },
                      child: const Text('Open Picker'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open Picker'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('Free Models Router'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('Auto Router'),
          80,
          scrollable: find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Auto Router'), findsOneWidget);
        expect(find.text('Dynamic'), findsOneWidget);

        // Enter a non-matching query so the empty-filter state also validates at 360x640 + IME.
        final searchField = find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.hintText == 'Search model name or ID...',
        );
        await tester.enterText(searchField, 'does-not-exist-xyz');
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('No matching models'), findsOneWidget);

        await tester.tap(find.text('Clear filters'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('GPT-4o Mini'),
          80,
          scrollable: find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('GPT-4o Mini'), findsOneWidget);

        await tester.tap(find.text('GPT-4o Mini'));
        await tester.pumpAndSettle();
        expect(selected?.id, 'openai/gpt-4o-mini');
      },
    );

    testWidgets('hides pricing/reasoning chips when catalog has minimal metadata and handles refresh failure', (tester) async {
      var refreshCount = 0;
      const minimalCatalog = ModelCatalogResult(
        hasPricingMetadata: false,
        hasContextMetadata: false,
        hasReasoningMetadata: false,
        models: [
          AiModelInfo(id: 'deepseek-chat', name: 'deepseek-chat'),
          AiModelInfo(id: 'deepseek-reasoner', name: 'deepseek-reasoner'),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ModelLookupSheet(
              catalog: minimalCatalog,
              currentModel: 'deepseek-chat',
              title: 'Select a Model',
              onRefresh: () async {
                refreshCount++;
                throw Exception('Upstream 503');
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.widgetWithText(FilterChip, 'Free'), findsNothing);
      expect(find.widgetWithText(FilterChip, 'Reasoning'), findsNothing);

      await tester.tap(find.byTooltip('Refresh models'));
      await tester.pumpAndSettle();

      expect(refreshCount, 1);
      expect(find.text('Upstream 503'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
    });
  });

  group('OnboardingScreen OpenRouter & local preset behavior', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      installChannelMocks();
    });

    tearDown(clearChannelMocks);

    Future<void> advanceToAiSetup(
      WidgetTester tester, {
      AiService? aiService,
    }) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(home: OnboardingScreen(aiService: aiService)),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Get Started'));
      await tester.pumpAndSettle();

      final nextBtn = find.text('Next');
      await tester.ensureVisible(nextBtn);
      await tester.tap(nextBtn);
      await tester.pumpAndSettle();
    }

    testWidgets(
      'selects OpenRouter preset, allows blank-key browse, toggles key visibility on Ollama vs Ollama Cloud, and blocks .X LAN placeholder',
      (tester) async {
        late Uri requestedUri;
        var requests = 0;

        final aiService = AiService(
          httpClientFactory: () => MockClient((request) async {
            requests++;
            requestedUri = request.url;
            return http.Response(
              jsonEncode({
                'data': [
                  {
                    'id': 'openrouter/free',
                    'name': 'Free Models Router',
                    'context_length': 200000,
                    'pricing': {'prompt': '0', 'completion': '0'},
                    'supported_parameters': ['tools', 'reasoning'],
                  },
                ],
              }),
              200,
            );
          }),
        );

        await advanceToAiSetup(tester, aiService: aiService);

        final openRouterCard = find.text('OpenRouter');
        await tester.ensureVisible(openRouterCard);
        await tester.tap(openRouterCard);
        await tester.pumpAndSettle();

        expect(
          find.textContaining('OpenRouter completions require an API key.'),
          findsOneWidget,
        );
        expect(find.text('API Key'), findsOneWidget);

        // Blank-key model catalog browse on OpenRouter hits /models anonymously.
        final browseBtn = find.byTooltip('Browse & search models');
        await tester.ensureVisible(browseBtn);
        await tester.tap(browseBtn);
        await tester.pumpAndSettle();

        expect(requests, 1);
        expect(requestedUri.toString(), 'https://openrouter.ai/api/v1/models');
        expect(find.text('Free Models Router'), findsOneWidget);

        await tester.tap(find.text('Free Models Router'));
        await tester.pumpAndSettle();

        // Ollama hides API Key field; Ollama Cloud URL keeps it visible.
        final ollamaCard = find.text('Ollama');
        await tester.ensureVisible(ollamaCard);
        await tester.tap(ollamaCard);
        await tester.pumpAndSettle();
        expect(find.text('API Key'), findsNothing);

        final baseUrlField = find.widgetWithText(
          TextField,
          'http://10.0.2.2:11434/v1',
        );
        await tester.enterText(baseUrlField, 'https://ollama.com/v1');
        await tester.pumpAndSettle();
        expect(find.text('API Key'), findsOneWidget);

        // Placeholder LAN .X host fails locally without touching HTTP client.
        await tester.enterText(
          find.widgetWithText(TextField, 'https://ollama.com/v1'),
          'http://192.168.1.X:8080/v1',
        );
        await tester.pumpAndSettle();

        final requestsBeforeLanBrowse = requests;
        await tester.ensureVisible(browseBtn);
        await tester.tap(browseBtn);
        await tester.pumpAndSettle();

        expect(requests, requestsBeforeLanBrowse);
        expect(find.textContaining('Replace ".X"'), findsOneWidget);
      },
    );

    testWidgets(
      'preserves and restores saved and draft API keys when switching provider cards',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'api_provider': 'nvidia',
          'api_key': 'nvapi-onboarding',
          'api_base_url': 'https://integrate.api.nvidia.com/v1',
          'api_model': 'z-ai/glm-5.2',
          'api_keys_by_provider': jsonEncode({
            'nvidia': 'nvapi-onboarding',
          }),
        });

        final aiService = AiService();
        await advanceToAiSetup(tester, aiService: aiService);

        TextField apiKeyField() => tester.widget<TextField>(
          find.byWidgetPredicate(
            (w) => w is TextField && w.decoration?.labelText == 'API Key',
          ),
        );
        Finder apiKeyFinder() => find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.labelText == 'API Key',
        );

        final providerStripScrollable = find.descendant(
          of: find.byWidgetPredicate(
            (w) => w is ListView && w.scrollDirection == Axis.horizontal,
          ),
          matching: find.byType(Scrollable),
        );

        Future<void> tapProviderCard(String label) async {
          final target = find.text(label);
          if (target.evaluate().isEmpty) {
            await tester.scrollUntilVisible(
              target,
              150,
              scrollable: providerStripScrollable,
            );
          }
          await tester.ensureVisible(target);
          await tester.tap(target);
          await tester.pumpAndSettle();
        }

        expect(apiKeyField().controller?.text, 'nvapi-onboarding');

        // Switch to OpenRouter and type a draft key.
        await tapProviderCard('OpenRouter');
        expect(apiKeyField().controller?.text, '');

        await tester.enterText(apiKeyFinder(), 'sk-or-draft');
        await tester.pumpAndSettle();

        // Switch to Custom clears UI fields without erasing saved keys.
        await tapProviderCard('Custom');
        expect(apiKeyField().controller?.text, '');

        // Switch back to NVIDIA and OpenRouter to verify restoration.
        if (find.text('NVIDIA').evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            find.text('NVIDIA'),
            -150,
            scrollable: providerStripScrollable,
          );
        }
        await tapProviderCard('NVIDIA');
        expect(apiKeyField().controller?.text, 'nvapi-onboarding');

        if (find.text('OpenRouter').evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            find.text('OpenRouter'),
            -150,
            scrollable: providerStripScrollable,
          );
        }
        await tapProviderCard('OpenRouter');
        expect(apiKeyField().controller?.text, 'sk-or-draft');
      },
    );
  });
}
