import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:private_agent/services/ai_service.dart';

class _RecordingHttpClient extends http.BaseClient {
  final Future<http.StreamedResponse> Function(
    http.BaseRequest request,
    int callIndex,
  ) handler;
  int calls = 0;
  final List<String> bodies = [];

  _RecordingHttpClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    calls++;
    if (request is http.Request) {
      bodies.add(request.body);
    } else {
      bodies.add('');
    }
    return handler(request, calls);
  }
}

http.StreamedResponse _jsonResponse(Object payload, {int statusCode = 200}) {
  return http.StreamedResponse(
    Stream<List<int>>.fromIterable([utf8.encode(jsonEncode(payload))]),
    statusCode,
    headers: {'content-type': 'application/json'},
  );
}

http.StreamedResponse _sseResponse(List<String> frames, {int statusCode = 200}) {
  return http.StreamedResponse(
    Stream<List<int>>.fromIterable(frames.map(utf8.encode)),
    statusCode,
    headers: {'content-type': 'text/event-stream'},
  );
}

class _TestSequenceAiService extends AiService {
  final List<AiResponse> responses;
  int calls = 0;
  final List<int?> seenMinMaxTokens = [];

  _TestSequenceAiService(this.responses);

  @override
  bool get isConfigured => true;

  @override
  Future<AiResponse> sendTaskMessage(
    String systemPrompt,
    String prompt, {
    double? temperatureOverride,
    int? minMaxTokens,
  }) async {
    seenMinMaxTokens.add(minMaxTokens);
    final idx = calls < responses.length ? calls : responses.length - 1;
    calls++;
    return responses[idx];
  }
}

void main() {
  test('recognizes only the NVIDIA hosted API URL', () {
    expect(
      AiService.isNvidiaBaseUrl('https://integrate.api.nvidia.com/v1'),
      isTrue,
    );
    expect(AiService.isNvidiaBaseUrl('https://api.deepseek.com'), isFalse);
  });

  test('NVIDIA model picker keeps only verified free chat models', () {
    final models = AiService.filterNvidiaFreeModels([
      'paid/partner-model',
      'nvidia/nemotron-3-super-120b-a12b',
      'nvidia/embed-qa-4',
      'openai/gpt-oss-20b',
    ]);

    expect(models, ['nvidia/nemotron-3-super-120b-a12b', 'openai/gpt-oss-20b']);
  });

  test('GLM is the default NVIDIA model', () {
    expect(AiService.nvidiaDefaultModel, 'z-ai/glm-5.2');
    expect(AiService.nvidiaFreeChatModels.first, 'z-ai/glm-5.2');
  });

  test('parseAction extracts JSON actions cleanly including prose-prefixed fenced responses', () {
    final ai = AiService();

    final raw = ai.parseAction(
      '{"action": "execute_task", "params": {"goal": "open whatsapp"}, "response": "Opening WhatsApp"}',
    );
    expect(raw, isNotNull);
    expect(raw!.action, 'execute_task');
    expect(raw.params['goal'], 'open whatsapp');

    final prefixedFence = ai.parseAction(
      'Sure, running that now:\n```json\n{"action": "execute_task", "params": {"goal": "check whatsapp"}, "response": "Checking"}\n```',
    );
    expect(prefixedFence, isNotNull);
    expect(prefixedFence!.action, 'execute_task');
    expect(prefixedFence.params['goal'], 'check whatsapp');

    final plainChat = ai.parseAction('Hello! How can I help you today?');
    expect(plainChat, isNull);
  });

  group('extractJsonObject & sendStructuredJsonRequest resilience', () {
    test('ignores unmatched braces inside strings and trailing extra braces or prose', () {
      const raw = '''
<think>Thinking with {unbalanced brace...</think>
{
  "skill": {
    "id": "demo_skill",
    "steps": [
      {
        "step_number": 1,
        "instruction": "Type {recipient or {{token in chat and send"
      }
    ]
  },
  "rationale": "Uses {recipient} safely"
}
}}}
Note: customize {another_placeholder} if desired.
''';
      final extracted = AiService.extractJsonObject(raw);
      final decoded = jsonDecode(extracted) as Map<String, dynamic>;
      expect((decoded['skill'] as Map)['id'], 'demo_skill');
      expect(decoded['rationale'], 'Uses {recipient} safely');
    });

    test('repairs truncated steps array and mismatched }}} instead of corrupting closing order', () {
      const truncatedAtStep = '''
{
  "skill": {
    "id": "wa_reply",
    "steps": [
      {
        "step_number": 1,
        "instruction": "Open WhatsApp"
      }
''';
      final decoded1 = jsonDecode(AiService.extractJsonObject(truncatedAtStep))
          as Map<String, dynamic>;
      final steps1 = (decoded1['skill'] as Map)['steps'] as List;
      expect(steps1.length, 1);

      const omittedBracketTripleBrace = '''
{
  "skill": {
    "id": "wa_reply_2",
    "steps": [
      {
        "step_number": 1,
        "instruction": "Tap Send"
      }
      }}}
''';
      final decoded2 = jsonDecode(
        AiService.extractJsonObject(omittedBracketTripleBrace),
      ) as Map<String, dynamic>;
      expect((decoded2['skill'] as Map)['id'], 'wa_reply_2');
      expect(((decoded2['skill'] as Map)['steps'] as List).length, 1);
    });

    test('sanitizes comments, trailing commas, raw newlines, invalid regex escapes, and truncated strings', () {
      const messy = '''
```json
{
  // explanatory comment
  "skill": {
    "id": "regex_test",
    "steps": [
      {
        "step_number": 1,
        "instruction": "Line one
Line two with \\d+ digits",
        "expected_element_hint": "OK",
      },
    ],
  },
  "rationale": "Truncated explanation mid-sentence
''';
      final decoded =
          jsonDecode(AiService.extractJsonObject(messy)) as Map<String, dynamic>;
      final skill = decoded['skill'] as Map<String, dynamic>;
      expect(skill['id'], 'regex_test');
      final steps = skill['steps'] as List;
      expect(steps.length, 1);
      expect((steps.first as Map)['instruction'], contains('Line one\nLine two'));
      expect(decoded['rationale'], 'Truncated explanation mid-sentence');
    });

    test('sendStructuredJsonRequest retries on parse failure when parseRetries > 0', () async {
      final seqAi = _TestSequenceAiService([
        AiResponse('Sorry, let me think about that first.', 50,
            finishReason: 'length'),
        AiResponse(
          jsonEncode({'ok': true, 'recovered': 'yes'}),
          80,
          finishReason: 'stop',
        ),
      ]);

      final res = await seqAi.sendStructuredJsonRequest(
        systemPrompt: 'sys',
        prompt: 'user',
        minMaxTokens: 4096,
        parseRetries: 1,
      );

      expect(res['ok'], isTrue);
      expect(res['recovered'], 'yes');
      expect(seqAi.calls, 2);
      expect(seqAi.seenMinMaxTokens, [4096, 8192]);
    });

    test('quotes unquoted bare string values and handles prose starting with numbers or booleans', () {
      const bareReasoning = '''
{
  "criteria_met": false,
  "reasoning": The response typing failed (Step 4) and no message was sent.
}
''';
      final decoded1 =
          jsonDecode(AiService.extractJsonObject(bareReasoning))
              as Map<String, dynamic>;
      expect(decoded1['criteria_met'], isFalse);
      expect(
        decoded1['reasoning'],
        'The response typing failed (Step 4) and no message was sent.',
      );

      const missingOpeningQuoteOnly = '''
{
  "criteria_met": false,
  "reasoning": Typing failed, no reply.",
  "step": 4
}
''';
      final decoded2 =
          jsonDecode(AiService.extractJsonObject(missingOpeningQuoteOnly))
              as Map<String, dynamic>;
      expect(decoded2['criteria_met'], isFalse);
      expect(decoded2['reasoning'], 'Typing failed, no reply.');
      expect(decoded2['step'], 4);

      const proseNumberAndBool = '''
{
  "ok": true,
  "count": 4,
  "note": 4 steps failed after click,
  "summary": true cause is unfocused EditText
}
''';
      final decoded3 =
          jsonDecode(AiService.extractJsonObject(proseNumberAndBool))
              as Map<String, dynamic>;
      expect(decoded3['ok'], isTrue);
      expect(decoded3['count'], 4);
      expect(decoded3['note'], '4 steps failed after click');
      expect(decoded3['summary'], 'true cause is unfocused EditText');
    });
  });

  group('AiService presets, reasoning tokens, SSE streaming & error safety', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('provider URL detectors normalize paths cleanly', () {
      expect(
        AiService.isOpenRouterBaseUrl('https://openrouter.ai/api/v1/chat/completions/'),
        isTrue,
      );
      expect(AiService.isOpenRouterBaseUrl('https://api.deepseek.com'), isFalse);
      expect(
        AiService.isNvidiaBaseUrl('https://integrate.api.nvidia.com/v1/models'),
        isTrue,
      );
      expect(AiService.isNvidiaBaseUrl('https://openrouter.ai/api/v1'), isFalse);
    });

    test('stateless reasoning token floor raises effective max tokens without mutating prefs', () async {
      final service = AiService();

      SharedPreferences.setMockInitialValues({
        'api_key': 'sk-test',
        'api_base_url': 'https://openrouter.ai/api/v1',
        'api_model': 'openrouter/free',
        'api_max_tokens': 1024,
      });
      await service.init(forceReload: true);
      expect(service.effectiveMaxTokensForTest, 4096);

      await service.saveSettings(
        apiKey: 'sk-test',
        model: 'deepseek/deepseek-r1:free',
      );
      expect(service.effectiveMaxTokensForTest, 4096);

      await service.saveSettings(
        apiKey: 'sk-test',
        baseUrl: 'https://api.deepseek.com',
        model: 'deepseek-chat',
      );
      expect(service.effectiveMaxTokensForTest, 1024);

      await service.saveAdvancedSettings(
        temperature: 1.0,
        maxTokens: 8192,
        useScreenCompression: true,
        useSystemPrompt: true,
      );
      await service.saveSettings(
        apiKey: 'sk-test',
        baseUrl: 'https://integrate.api.nvidia.com/v1',
        model: 'z-ai/glm-5.2',
      );
      expect(service.effectiveMaxTokensForTest, 8192);
    });

    test('init(forceReload: true) reloads cross-isolate changes and clearConfiguration clears creds', () async {
      final service = AiService();
      await service.saveSettings(
        apiKey: 'sk-one',
        baseUrl: 'https://openrouter.ai/api/v1',
        model: 'openrouter/free',
      );

      SharedPreferences.setMockInitialValues({
        'api_key': 'sk-two',
        'api_base_url': 'https://api.deepseek.com/chat/completions',
        'api_model': 'deepseek-chat',
        'api_max_tokens': 2048,
      });
      await service.init(forceReload: true);
      expect(service.apiKey, 'sk-two');
      expect(service.baseUrl, 'https://api.deepseek.com');
      expect(service.model, 'deepseek-chat');

      await service.clearConfiguration();
      expect(service.apiKey, '');
      expect(service.baseUrl, '');
      expect(service.model, '');
      expect(service.isConfigured, isFalse);
    });

    test('sendMessageStream buffers cross-chunk <think> tags and rolls back history on empty length truncation', () async {
      late _RecordingHttpClient recordingClient;
      recordingClient = _RecordingHttpClient((request, callIndex) async {
        if (callIndex == 1) {
          return _sseResponse([
            'data: ${jsonEncode({'choices': [{'delta': {'reasoning': 'thinking step'}}]})}\n\n',
            'data: ${jsonEncode({'choices': [{'delta': {'content': '<thi'}}]})}\n\n',
            'data: ${jsonEncode({'choices': [{'delta': {'content': 'nk>hidden'}}]})}\n\n',
            'data: ${jsonEncode({'choices': [{'delta': {'content': '</thi'}}]})}\n\n',
            'data: ${jsonEncode({'choices': [{'delta': {'content': 'nk>Hello '}}]})}\n\n',
            'data: ${jsonEncode({'choices': [{'delta': {'content': 'world'}, 'finish_reason': 'stop'}]})}\n\n',
            'data: [DONE]\n\n',
          ]);
        }
        if (callIndex == 2) {
          return _sseResponse([
            'data: ${jsonEncode({'choices': [{'delta': {'reasoning': 'out of budget'}, 'finish_reason': 'length'}]})}\n\n',
            'data: [DONE]\n\n',
          ]);
        }
        return _sseResponse([
          'data: ${jsonEncode({'choices': [{'delta': {'content': 'Recovered'}, 'finish_reason': 'stop'}]})}\n\n',
          'data: [DONE]\n\n',
        ]);
      });

      final service = AiService(httpClientFactory: () => recordingClient);
      await service.saveSettings(
        apiKey: 'sk-stream-secret',
        baseUrl: 'https://openrouter.ai/api/v1',
        model: 'openrouter/free',
      );

      final firstOutput =
          await service.sendMessageStream('First question').join();
      expect(firstOutput, 'Hello world');

      Object? secondError;
      try {
        await service.sendMessageStream('Doomed question').drain<void>();
      } catch (e) {
        secondError = e;
      }
      expect(secondError.toString(), contains('Max Output Tokens'));
      expect(secondError.toString(), isNot(contains('NVIDIA')));

      final thirdOutput =
          await service.sendMessageStream('Third question').join();
      expect(thirdOutput, 'Recovered');

      final sentMessages = (jsonDecode(recordingClient.bodies[2])
              as Map<String, dynamic>)['messages'] as List<dynamic>;
      final encodedHistory = jsonEncode(sentMessages);
      expect(encodedHistory, contains('First question'));
      expect(encodedHistory, contains('Hello world'));
      expect(encodedHistory, isNot(contains('Doomed question')));
    });

    test('sendMessageStream surfaces SSE error frames with secrets redacted', () async {
      final service = AiService(
        httpClientFactory: () => _RecordingHttpClient(
          (_, __) async => _sseResponse([
            'data: ${jsonEncode({'error': {'message': 'Bad upstream sk-secret-abc'}})}\n\n',
          ]),
        ),
      );
      await service.saveSettings(
        apiKey: 'sk-secret-abc',
        baseUrl: 'https://openrouter.ai/api/v1',
        model: 'openrouter/free',
      );

      Object? caught;
      try {
        await service.sendMessageStream('Hi').drain<void>();
      } catch (e) {
        caught = e;
      }
      expect(caught.toString(), contains('Bad upstream'));
      expect(caught.toString(), isNot(contains('sk-secret-abc')));
    });

    test('sendMessage rolls back failed user turn and scrubs secrets', () async {
      late _RecordingHttpClient recordingClient;
      recordingClient = _RecordingHttpClient((_, callIndex) async {
        if (callIndex == 1) {
          return _jsonResponse(
            {'error': {'message': 'Denied for sk-msg-secret'}},
            statusCode: 500,
          );
        }
        return _jsonResponse({
          'choices': [
            {
              'message': {'content': 'OK now'},
            },
          ],
        });
      });

      final service = AiService(httpClientFactory: () => recordingClient);
      await service.saveSettings(
        apiKey: 'sk-msg-secret',
        baseUrl: 'https://api.deepseek.com',
        model: 'deepseek-chat',
      );

      Object? caught;
      try {
        await service.sendMessage('Failing turn', isAgentMode: false);
      } catch (e) {
        caught = e;
      }
      expect(caught.toString(), contains('API error (500)'));
      expect(caught.toString(), isNot(contains('sk-msg-secret')));

      final ok = await service.sendMessage('Clean turn', isAgentMode: false);
      expect(ok, 'OK now');

      final payload =
          jsonDecode(recordingClient.bodies.last) as Map<String, dynamic>;
      expect(jsonEncode(payload['messages']), isNot(contains('Failing turn')));
      expect(jsonEncode(payload['messages']), contains('Clean turn'));
    });

    test('sendTaskMessage stops immediately on non-retryable 402 while retrying 429', () async {
      final nonRetryClient = _RecordingHttpClient(
        (_, __) async => _jsonResponse(
          {'error': {'message': 'Insufficient credits'}},
          statusCode: 402,
        ),
      );
      final nonRetryService = AiService(httpClientFactory: () => nonRetryClient);
      await nonRetryService.saveSettings(
        apiKey: 'sk-task-secret',
        baseUrl: 'https://openrouter.ai/api/v1',
        model: 'openrouter/free',
      );

      await expectLater(
        nonRetryService.sendTaskMessage('sys', 'prompt'),
        throwsA(
          predicate((e) => e.toString().contains('API error (402)')),
        ),
      );
      expect(nonRetryClient.calls, 1);

      var cancelled = false;
      final retryClient = _RecordingHttpClient((_, __) async {
        // Flip cancellation after the 429 enters the retry wait loop rather than
        // before catch(e), so this proves 429 is treated as retryable.
        Future<void>.delayed(
          const Duration(milliseconds: 120),
          () => cancelled = true,
        );
        return _jsonResponse(
          {'error': {'message': 'Too many requests'}},
          statusCode: 429,
        );
      });
      final retryService = AiService(httpClientFactory: () => retryClient);
      await retryService.saveSettings(
        apiKey: 'sk-task-secret',
        baseUrl: 'https://openrouter.ai/api/v1',
        model: 'openrouter/free',
      );

      await expectLater(
        AiService.runWithCancellationCheck(
          () => cancelled,
          () => retryService.sendTaskMessage('sys', 'prompt'),
        ),
        throwsA(
          predicate((e) => e.toString().contains('Task cancelled by user.')),
        ),
      );
      expect(retryClient.calls, 1);
    });

    test('migrates legacy api_key, saves/restores per-provider keys, and preserves map on clearConfiguration and updateProviderKey=false', () async {
      SharedPreferences.setMockInitialValues({
        'api_key': 'Bearer nvapi-legacy',
        'api_base_url': 'https://integrate.api.nvidia.com/v1',
        'api_model': 'z-ai/glm-5.2',
      });

      final service = AiService();
      await service.init(forceReload: true);

      // Legacy migration detects nvidia and normalizes Bearer prefix.
      expect(service.providerId, 'nvidia');
      expect(service.apiKeyForProvider('nvidia'), 'nvapi-legacy');
      expect(service.apiKeysByProvider, {'nvidia': 'nvapi-legacy'});

      // Save OpenRouter key separately; NVIDIA stays intact.
      await service.saveSettings(
        apiKey: 'sk-or-123',
        baseUrl: 'https://openrouter.ai/api/v1',
        model: 'openrouter/free',
        providerId: 'openrouter',
      );
      expect(service.providerId, 'openrouter');
      expect(service.apiKeyForProvider('openrouter'), 'sk-or-123');
      expect(service.apiKeyForProvider('nvidia'), 'nvapi-legacy');

      // Save a custom key.
      await service.saveSettings(
        apiKey: 'sk-custom-999',
        baseUrl: 'https://proxy.example.com/v1',
        model: 'custom-model',
        providerId: 'custom',
      );
      expect(service.apiKeyForProvider('custom'), 'sk-custom-999');

      // Switching provider / editing base URL with updateProviderKey: false
      // must not overwrite saved keys for the target provider.
      await service.saveSettings(
        apiKey: 'sk-or-123',
        baseUrl: 'https://other.example.com/v1',
        model: 'custom-model',
        providerId: 'custom',
        updateProviderKey: false,
      );
      expect(service.providerId, 'custom');
      expect(service.apiKey, 'sk-or-123');
      expect(service.apiKeyForProvider('custom'), 'sk-custom-999');
      expect(service.apiKeyForProvider('openrouter'), 'sk-or-123');
      expect(service.apiKeyForProvider('nvidia'), 'nvapi-legacy');

      // Clearing configuration preserves saved per-provider keys by default.
      await service.clearConfiguration();
      expect(service.isConfigured, isFalse);
      expect(service.apiKey, '');
      expect(service.apiKeyForProvider('nvidia'), 'nvapi-legacy');
      expect(service.apiKeyForProvider('openrouter'), 'sk-or-123');
      expect(service.apiKeyForProvider('custom'), 'sk-custom-999');

      // Reload from SharedPreferences confirms persistence.
      final reloaded = AiService();
      await reloaded.init(forceReload: true);
      expect(reloaded.providerId, 'custom');
      expect(reloaded.apiKeyForProvider('nvidia'), 'nvapi-legacy');
      expect(reloaded.apiKeyForProvider('openrouter'), 'sk-or-123');
      expect(reloaded.apiKeyForProvider('custom'), 'sk-custom-999');

      // Clearing a single provider key removes only that entry.
      await reloaded.saveSettings(
        apiKey: '',
        providerId: 'nvidia',
        updateProviderKey: true,
      );
      expect(reloaded.apiKeyForProvider('nvidia'), '');
      expect(reloaded.apiKeyForProvider('openrouter'), 'sk-or-123');
      expect(reloaded.apiKeyForProvider('custom'), 'sk-custom-999');

      // Explicit preserveProviderKeys: false clears active entry for current provider.
      await reloaded.saveSettings(
        apiKey: 'sk-or-123',
        providerId: 'openrouter',
        updateProviderKey: false,
      );
      await reloaded.clearConfiguration(preserveProviderKeys: false);
      expect(reloaded.apiKeyForProvider('openrouter'), '');
      expect(reloaded.apiKeyForProvider('custom'), 'sk-custom-999');
    });

    test('init(forceReload: true) ignores malformed api_keys_by_provider JSON and unknown preset IDs', () async {
      SharedPreferences.setMockInitialValues({
        'api_provider': 'unknown_provider',
        'api_keys_by_provider': '{not valid json',
        'api_base_url': 'https://api.groq.com/openai/v1',
        'api_key': 'gsk-legacy',
      });

      final service = AiService();
      await service.init(forceReload: true);
      expect(service.providerId, 'groq');
      expect(service.apiKeyForProvider('groq'), 'gsk-legacy');

      SharedPreferences.setMockInitialValues({
        'api_provider': 'deepseek',
        'api_keys_by_provider': jsonEncode({
          'deepseek': 'sk-ds',
          'bad_id': 'sk-drop-me',
          'nvidia': '   ',
        }),
        'api_base_url': 'https://api.deepseek.com',
        'api_key': 'sk-ds',
      });
      await service.init(forceReload: true);
      expect(service.apiKeysByProvider, {'deepseek': 'sk-ds'});
    });
  });
}
