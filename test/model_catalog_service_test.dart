import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:private_agent/models/ai_model_info.dart';
import 'package:private_agent/services/model_catalog_service.dart';

void main() {
  group('ModelCatalogService URL & preset helpers', () {
    test('normalizeBaseUrl strips endpoint suffixes and upgrades non-LAN http', () {
      expect(
        ModelCatalogService.normalizeBaseUrl(
          '  https://openrouter.ai/api/v1/chat/completions/  ',
        ),
        'https://openrouter.ai/api/v1',
      );
      expect(
        ModelCatalogService.normalizeBaseUrl(
          'https://openrouter.ai/api/v1/models/user/',
        ),
        'https://openrouter.ai/api/v1',
      );
      expect(
        ModelCatalogService.normalizeBaseUrl(
          'https://openrouter.ai/api/v1/models',
        ),
        'https://openrouter.ai/api/v1',
      );
      expect(
        ModelCatalogService.normalizeBaseUrl('http://openrouter.ai/api/v1/'),
        'https://openrouter.ai/api/v1',
      );
      expect(
        ModelCatalogService.normalizeBaseUrl('http://ollama.com/v1/'),
        'https://ollama.com/v1',
      );
      expect(
        ModelCatalogService.normalizeBaseUrl('http://192.168.1.50:8080/v1/'),
        'http://192.168.1.50:8080/v1',
      );
      expect(
        ModelCatalogService.normalizeBaseUrl('http://10.0.2.2:11434/v1'),
        'http://10.0.2.2:11434/v1',
      );
    });

    test('isPlaceholderLanHost and isLocalOrLanBaseUrl handle LAN, Tailscale, and cloud hosts', () {
      expect(ModelCatalogService.isPlaceholderLanHost('192.168.1.X'), isTrue);
      expect(ModelCatalogService.isPlaceholderLanHost('192.168.1.50'), isFalse);

      expect(
        ModelCatalogService.isLocalOrLanBaseUrl('https://ollama.com/v1'),
        isFalse,
      );
      expect(
        ModelCatalogService.isLocalOrLanBaseUrl('http://10.0.2.2:11434/v1'),
        isTrue,
      );
      expect(
        ModelCatalogService.isLocalOrLanBaseUrl('http://mybox.local:1234/v1'),
        isTrue,
      );
      expect(
        ModelCatalogService.isLocalOrLanBaseUrl('http://100.64.0.10:8080/v1'),
        isTrue,
      );
    });

    test('detectPresetIdFromBaseUrl maps canonical hosts and falls back to custom', () {
      expect(
        ModelCatalogService.detectPresetIdFromBaseUrl('https://openrouter.ai/api/v1'),
        'openrouter',
      );
      expect(
        ModelCatalogService.detectPresetIdFromBaseUrl('https://integrate.api.nvidia.com/v1'),
        'nvidia',
      );
      expect(
        ModelCatalogService.detectPresetIdFromBaseUrl('https://api.deepseek.com'),
        'deepseek',
      );
      expect(
        ModelCatalogService.detectPresetIdFromBaseUrl('https://api.groq.com/openai/v1'),
        'groq',
      );
      expect(
        ModelCatalogService.detectPresetIdFromBaseUrl('https://ollama.com/v1'),
        'ollama_cloud',
      );
      expect(
        ModelCatalogService.detectPresetIdFromBaseUrl('http://10.0.2.2:11434/v1'),
        'ollama',
      );
      expect(
        ModelCatalogService.detectPresetIdFromBaseUrl('http://192.168.1.42:8080/v1'),
        'local',
      );
      expect(
        ModelCatalogService.detectPresetIdFromBaseUrl('https://proxy.example.com/v1'),
        'custom',
      );
    });

    test('inferReasoningFromId matches default reasoning models and token tags', () {
      expect(ModelCatalogService.inferReasoningFromId('openrouter/free'), isTrue);
      expect(ModelCatalogService.inferReasoningFromId('z-ai/glm-5.2'), isTrue);
      expect(ModelCatalogService.inferReasoningFromId('deepseek/deepseek-r1:free'), isTrue);
      expect(ModelCatalogService.inferReasoningFromId('qwen/qwq-32b'), isTrue);
      expect(ModelCatalogService.inferReasoningFromId('openai/o3-mini'), isTrue);
      expect(ModelCatalogService.inferReasoningFromId('deepseek/deepseek-chat-v3'), isFalse);
    });
  });

  group('ModelCatalogService.fetchCatalog routing & auth', () {
    test('blocks placeholder LAN IP before performing HTTP request', () async {
      var calls = 0;
      final service = ModelCatalogService(
        httpClientFactory: () => MockClient((_) async {
          calls++;
          return http.Response('{}', 200);
        }),
      );

      await expectLater(
        service.fetchCatalog(baseUrl: 'http://192.168.1.X:8080/v1'),
        throwsA(
          isA<ModelCatalogException>().having(
            (e) => e.message,
            'message',
            contains('.X'),
          ),
        ),
      );
      expect(calls, 0);
    });

    test('blank key calls /models without Authorization header', () async {
      late Uri requestedUri;
      late Map<String, String> requestedHeaders;

      final service = ModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          requestedUri = request.url;
          requestedHeaders = request.headers;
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

      final result = await service.fetchCatalog(
        baseUrl: 'https://openrouter.ai/api/v1/chat/completions',
        apiKey: '   ',
      );

      expect(requestedUri.toString(), 'https://openrouter.ai/api/v1/models');
      expect(requestedHeaders.containsKey('Authorization'), isFalse);
      expect(requestedHeaders['HTTP-Referer'], ModelCatalogService.attributionReferer);
      expect(requestedHeaders['X-Title'], ModelCatalogService.attributionTitle);
      expect(result.sourceEndpoint, '/models');
      expect(result.models, hasLength(1));
      expect(result.models.first.isFree, isTrue);
      expect(result.models.first.supportsReasoning, isTrue);
    });

    test('keyed OpenRouter calls /models/user with normalized Bearer header and accepts empty 200', () async {
      late Uri requestedUri;
      late Map<String, String> requestedHeaders;

      final service = ModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          requestedUri = request.url;
          requestedHeaders = request.headers;
          return http.Response(jsonEncode({'data': <dynamic>[]}), 200);
        }),
      );

      final result = await service.fetchCatalog(
        baseUrl: 'https://openrouter.ai/api/v1/',
        apiKey: '  Bearer sk-or-v1-secret-token-123  ',
      );

      expect(
        requestedUri.toString(),
        'https://openrouter.ai/api/v1/models/user',
      );
      expect(
        requestedHeaders['Authorization'],
        'Bearer sk-or-v1-secret-token-123',
      );
      expect(result.sourceEndpoint, '/models/user');
      expect(result.models, isEmpty);
    });
  });

  group('ModelCatalogService pricing, metadata, filtering & sorting', () {
    test('classifies 4-state pricing, sub-cent precision, and payload-only metadata flags', () {
      final result = ModelCatalogService.parseCatalogItems([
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
          'context_length': 131072,
          'pricing': {'prompt': '0', 'completion': '0'},
          'supported_parameters': ['tools'],
        },
        {
          'id': 'anthropic/claude-sonnet-4',
          'name': 'Claude Sonnet 4',
          'context_length': 200000,
          'pricing': {'prompt': '0.000003', 'completion': '0.000015'},
          'supported_parameters': ['reasoning', 'temperature'],
        },
        {
          'id': 'tiny/ultra-cheap',
          'name': 'Ultra Cheap',
          'context_length': 64000,
          'pricing': {'prompt': '1e-11', 'completion': '5e-7'},
        },
        {
          'id': 'meta-llama/llama-3.3-70b-instruct:free',
          'name': 'Llama 3.3 70B Free',
        },
        {
          'id': 'custom/opaque-model',
          'name': 'Opaque Model',
        },
      ]);

      expect(result.hasPricingMetadata, isTrue);
      expect(result.hasContextMetadata, isTrue);
      expect(result.hasReasoningMetadata, isTrue);

      final byId = {for (final m in result.models) m.id: m};

      expect(byId['openrouter/auto']!.pricingTier, ModelPricingTier.dynamic);
      expect(byId['openrouter/auto']!.isFree, isFalse);
      expect(byId['openrouter/auto']!.formattedPriceLabel, 'Dynamic');
      expect(byId['openrouter/auto']!.formattedContextLabel, '2M ctx');

      expect(byId['openrouter/free']!.pricingTier, ModelPricingTier.free);
      expect(byId['openrouter/free']!.formattedPriceLabel, 'FREE');
      expect(byId['openrouter/free']!.formattedContextLabel, '128K ctx');
      expect(byId['openrouter/free']!.supportsReasoning, isTrue);

      expect(byId['anthropic/claude-sonnet-4']!.pricingTier, ModelPricingTier.paid);
      expect(byId['anthropic/claude-sonnet-4']!.promptPricePerMillion, closeTo(3.0, 1e-9));
      expect(byId['anthropic/claude-sonnet-4']!.completionPricePerMillion, closeTo(15.0, 1e-9));
      expect(byId['anthropic/claude-sonnet-4']!.formattedPriceLabel, r'$3.00 / $15.00 / 1M');
      expect(byId['anthropic/claude-sonnet-4']!.supportsReasoning, isTrue);

      expect(byId['tiny/ultra-cheap']!.pricingTier, ModelPricingTier.paid);
      expect(byId['tiny/ultra-cheap']!.formattedPriceLabel, r'<$0.0001 / $0.5 / 1M');

      expect(byId['meta-llama/llama-3.3-70b-instruct:free']!.pricingTier, ModelPricingTier.free);
      expect(byId['meta-llama/llama-3.3-70b-instruct:free']!.formattedPriceLabel, 'FREE');

      expect(byId['custom/opaque-model']!.pricingTier, ModelPricingTier.unknown);
      expect(byId['custom/opaque-model']!.formattedPriceLabel, isNull);
    });

    test('sets metadata flags false on minimal OpenAI-style payloads', () {
      final result = ModelCatalogService.parseCatalogItems([
        {'id': 'deepseek-chat'},
        {'id': 'deepseek-reasoner'},
      ]);

      expect(result.hasPricingMetadata, isFalse);
      expect(result.hasContextMetadata, isFalse);
      expect(result.hasReasoningMetadata, isFalse);

      final byId = {for (final m in result.models) m.id: m};
      expect(byId['deepseek-chat']!.pricingTier, ModelPricingTier.unknown);
      expect(byId['deepseek-chat']!.supportsReasoning, isFalse);
      expect(byId['deepseek-reasoner']!.supportsReasoning, isTrue);
    });

    test('intersects NVIDIA /models against nvidiaFreeChatModels and preserves curated order', () {
      final result = ModelCatalogService.parseCatalogItems([
        {'id': 'meta/llama-3.3-70b-instruct'},
        {'id': 'non-chat/embedding-v1'},
        {'id': 'z-ai/glm-5.2'},
        {'id': 'deepseek-ai/deepseek-v4-flash'},
      ], isNvidia: true);

      expect(
        result.models.map((m) => m.id).toList(),
        [
          'z-ai/glm-5.2',
          'meta/llama-3.3-70b-instruct',
          'deepseek-ai/deepseek-v4-flash',
        ],
      );
      expect(result.models.every((m) => m.isNvidiaVerifiedFree && m.isFree), isTrue);

      final preserved = ModelCatalogService.filterAndSort(
        result,
        sort: ModelLookupSort.priceAsc,
        preserveInputOrder: true,
      );
      expect(
        preserved.map((m) => m.id).toList(),
        [
          'z-ai/glm-5.2',
          'meta/llama-3.3-70b-instruct',
          'deepseek-ai/deepseek-v4-flash',
        ],
      );
    });

    test('filterAndSort handles freeOnly, reasoningOnly, search, and all sort orders', () {
      final result = ModelCatalogService.parseCatalogItems([
        {
          'id': 'z-paid-cheap',
          'name': 'Cheap Model',
          'context_length': 32000,
          'pricing': {'prompt': '0.0000001', 'completion': '0.0000002'},
          'supported_parameters': ['tools'],
        },
        {
          'id': 'a-dynamic-router',
          'name': 'Dynamic Router',
          'context_length': 128000,
          'pricing': {'prompt': '-1', 'completion': '-1'},
          'supported_parameters': ['reasoning'],
        },
        {
          'id': 'm-free-reasoner',
          'name': 'Free Reasoner',
          'context_length': 64000,
          'pricing': {'prompt': '0', 'completion': '0'},
          'supported_parameters': ['reasoning'],
        },
        {
          'id': 'b-unknown-price',
          'name': 'Unknown Price',
          'pricing': null,
        },
      ]);

      final freeOnly = ModelCatalogService.filterAndSort(
        result,
        freeOnly: true,
        sort: ModelLookupSort.alphabetical,
      );
      expect(freeOnly.map((m) => m.id).toList(), ['m-free-reasoner']);

      final reasoningFree = ModelCatalogService.filterAndSort(
        result,
        freeOnly: true,
        reasoningOnly: true,
      );
      expect(reasoningFree.map((m) => m.id).toList(), ['m-free-reasoner']);

      final byPrice = ModelCatalogService.filterAndSort(
        result,
        sort: ModelLookupSort.priceAsc,
      );
      expect(
        byPrice.map((m) => m.id).toList(),
        [
          'm-free-reasoner',
          'z-paid-cheap',
          'a-dynamic-router',
          'b-unknown-price',
        ],
      );

      final byContext = ModelCatalogService.filterAndSort(
        result,
        sort: ModelLookupSort.largestContext,
      );
      expect(
        byContext.map((m) => m.id).toList(),
        [
          'a-dynamic-router',
          'm-free-reasoner',
          'z-paid-cheap',
          'b-unknown-price',
        ],
      );

      final searched = ModelCatalogService.filterAndSort(
        result,
        query: 'dynamic',
        sort: ModelLookupSort.alphabetical,
      );
      expect(searched.map((m) => m.id).toList(), ['a-dynamic-router']);
    });
  });

  group('ModelCatalogService error handling & secret redaction', () {
    test('maps HTTP 401/402/404/429 and scrubs echoed secrets', () async {
      Future<ModelCatalogException> fetchErrorForStatus(
        int status, {
        String body = '',
        Map<String, String> headers = const {},
        String key = 'sk-or-v1-supersecret999',
      }) async {
        final service = ModelCatalogService(
          httpClientFactory: () => MockClient(
            (_) async => http.Response(body, status, headers: headers),
          ),
        );
        try {
          await service.fetchCatalog(
            baseUrl: 'https://openrouter.ai/api/v1',
            apiKey: key,
          );
          fail('Expected ModelCatalogException for status $status');
        } on ModelCatalogException catch (e) {
          return e;
        }
      }

      final e401 = await fetchErrorForStatus(
        401,
        body: jsonEncode({
          'error': {'message': 'Invalid key sk-or-v1-supersecret999'},
        }),
      );
      expect(e401.statusCode, 401);
      expect(e401.message, contains('clear it'));
      expect(e401.details ?? '', isNot(contains('sk-or-v1-supersecret999')));

      final e402 = await fetchErrorForStatus(
        402,
        body: jsonEncode({'error': {'message': 'Insufficient credits'}}),
      );
      expect(e402.statusCode, 402);
      expect(e402.message, contains('402'));

      final e404 = await fetchErrorForStatus(404);
      expect(e404.statusCode, 404);
      expect(e404.message, contains('404'));

      final e429 = await fetchErrorForStatus(
        429,
        headers: {'retry-after': '12'},
      );
      expect(e429.statusCode, 429);
      expect(e429.message, contains('Retry in 12s.'));
    });

    test('surfaces TimeoutException and redacts secret in network exceptions', () async {
      final timeoutService = ModelCatalogService(
        httpClientFactory: () => MockClient(
          (_) => Future<http.Response>.error(TimeoutException('timed out')),
        ),
      );
      await expectLater(
        timeoutService.fetchCatalog(baseUrl: 'https://openrouter.ai/api/v1'),
        throwsA(
          isA<ModelCatalogException>().having(
            (e) => e.message,
            'message',
            contains('timed out'),
          ),
        ),
      );

      final netService = ModelCatalogService(
        httpClientFactory: () => MockClient(
          (_) => Future<http.Response>.error(
            Exception('Failed for Bearer sk-or-v1-leakme42'),
          ),
        ),
      );
      await expectLater(
        netService.fetchCatalog(
          baseUrl: 'https://openrouter.ai/api/v1',
          apiKey: 'sk-or-v1-leakme42',
        ),
        throwsA(
          isA<ModelCatalogException>().having(
            (e) => e.message,
            'message',
            isNot(contains('sk-or-v1-leakme42')),
          ),
        ),
      );
    });
  });
}
