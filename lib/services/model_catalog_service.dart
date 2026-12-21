import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'package:http/http.dart' as http;
import '../models/ai_model_info.dart';
import '../models/mcp_server.dart';
import '../utils/json_helpers.dart';
import 'mcp_auth_provider.dart';

/// Fetches, normalizes, parses, filters, and sorts OpenAI-compatible and
/// OpenRouter model catalogs without holding cross-screen cache state.
class ModelCatalogService {
  static const Duration requestTimeout = Duration(seconds: 15);
  static const String attributionReferer =
      'https://github.com/nozelrosario/private-ai-agent';
  static const String attributionTitle = 'PrivateAgent';

  static final RegExp _reasoningIdPattern = RegExp(
    r'(?:^|[/:\-_])(r1|qwq|o1|o3|o4|thinking|reasoner|reasoning|glm)(?:$|[/:\-_])',
    caseSensitive: false,
  );

  static final RegExp _placeholderOctetPattern = RegExp(
    r'^(?:\d{1,3}|x)(?:\.(?:\d{1,3}|x)){3}$',
    caseSensitive: false,
  );

  final http.Client Function() _httpClientFactory;

  ModelCatalogService({http.Client Function()? httpClientFactory})
      : _httpClientFactory = httpClientFactory ?? http.Client.new;

  /// Trims whitespace, strips trailing slashes and OpenAI/OpenRouter endpoint
  /// suffixes, and upgrades cleartext `http://` to `https://` for non-LAN hosts.
  static String normalizeBaseUrl(String raw) {
    var url = raw.trim();
    if (url.isEmpty) return '';

    url = _stripTrailingSlashes(url);
    const suffixes = ['/chat/completions', '/models/user', '/models'];
    var changed = true;
    while (changed) {
      changed = false;
      final lower = url.toLowerCase();
      for (final suffix in suffixes) {
        if (lower.endsWith(suffix)) {
          url = _stripTrailingSlashes(
            url.substring(0, url.length - suffix.length),
          );
          changed = true;
          break;
        }
      }
    }

    final uri = Uri.tryParse(url);
    if (uri != null &&
        uri.scheme.toLowerCase() == 'http' &&
        uri.host.isNotEmpty &&
        !isLocalOrLanHost(uri.host)) {
      url = _stripTrailingSlashes(uri.replace(scheme: 'https').toString());
    }
    return url;
  }

  static String _stripTrailingSlashes(String value) {
    var out = value;
    while (out.endsWith('/')) {
      out = out.substring(0, out.length - 1);
    }
    return out;
  }

  static String normalizeApiKey(String raw) {
    var clean = raw.trim();
    if (clean.toLowerCase().startsWith('bearer ')) {
      clean = clean.substring(7).trim();
    }
    return clean;
  }

  static bool isOpenRouterBaseUrl(String baseUrl) {
    final uri = Uri.tryParse(normalizeBaseUrl(baseUrl));
    return uri?.host.toLowerCase() == 'openrouter.ai';
  }

  static bool isNvidiaBaseUrl(String baseUrl) {
    final uri = Uri.tryParse(normalizeBaseUrl(baseUrl));
    return uri?.host.toLowerCase() == 'integrate.api.nvidia.com';
  }

  static bool isPlaceholderLanHost(String rawHost) {
    final host = rawHost.trim().toLowerCase();
    return host.isNotEmpty &&
        _placeholderOctetPattern.hasMatch(host) &&
        host.split('.').contains('x');
  }

  static bool isLocalOrLanHost(String rawHost) {
    return McpServerConfig.isLanOrTailscaleHost(rawHost) ||
        isPlaceholderLanHost(rawHost);
  }

  static bool isLocalOrLanBaseUrl(String baseUrl) {
    final uri = Uri.tryParse(baseUrl.trim());
    if (uri == null || uri.host.trim().isEmpty) return false;
    return isLocalOrLanHost(uri.host);
  }

  static String detectPresetIdFromBaseUrl(String baseUrl) {
    final normalized = normalizeBaseUrl(baseUrl);
    final uri = Uri.tryParse(normalized);
    final host = uri?.host.toLowerCase() ?? '';
    if (host == 'openrouter.ai') return 'openrouter';
    if (host == 'integrate.api.nvidia.com') return 'nvidia';
    if (host == 'api.deepseek.com') return 'deepseek';
    if (host == 'api.groq.com') return 'groq';
    if (host == 'ollama.com') return 'ollama_cloud';
    if (host.isNotEmpty && isLocalOrLanHost(host)) {
      if (uri != null && uri.hasPort && uri.port == 11434) {
        return 'ollama';
      }
      return 'local';
    }
    return 'custom';
  }

  static bool inferReasoningFromId(String modelId) {
    final id = modelId.trim();
    if (id.isEmpty) return false;
    if (id == AiProviderPreset.nvidiaDefaultModel ||
        id == AiProviderPreset.openRouterDefaultModel) {
      return true;
    }
    return _reasoningIdPattern.hasMatch(id);
  }

  /// Extracts a human-readable error message from OpenAI / OpenRouter JSON payloads.
  static String extractApiErrorMessage(String rawBody) {
    final trimmed = rawBody.trim();
    if (trimmed.isEmpty) return '';
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final err = decoded['error'];
        if (err is Map) {
          final msg = err['message']?.toString().trim() ?? '';
          final metadata = err['metadata'];
          final rawMeta = metadata is Map
              ? (metadata['raw']?.toString().trim() ?? '')
              : '';
          if (rawMeta.isNotEmpty &&
              (msg.isEmpty ||
                  msg.toLowerCase() == 'provider returned error')) {
            return msg.isEmpty ? rawMeta : '$msg ($rawMeta)';
          }
          if (msg.isNotEmpty) return msg;
        } else if (err is String && err.trim().isNotEmpty) {
          return err.trim();
        }
        final topMessage = decoded['message']?.toString().trim() ?? '';
        if (topMessage.isNotEmpty) return topMessage;
      }
    } catch (_) {}
    return trimmed;
  }

  static String _scrubAndTruncate(String text, List<String> extraSecrets) {
    final scrubbed = McpSecretRedactor.scrubText(
      text,
      extraSecrets: extraSecrets,
    ).trim();
    if (scrubbed.length <= 220) return scrubbed;
    return '${scrubbed.substring(0, 217)}...';
  }

  /// Fetches and projects `/models` (or OpenRouter `/models/user` when keyed)
  /// live from [baseUrl], surfacing redacted HTTP/timeout errors.
  Future<ModelCatalogResult> fetchCatalog({
    required String baseUrl,
    String apiKey = '',
  }) async {
    final normalizedBase = normalizeBaseUrl(baseUrl);
    if (normalizedBase.isEmpty) {
      throw const ModelCatalogException(
        'Please enter an API Base URL first.',
      );
    }

    final parsedBase = Uri.tryParse(normalizedBase);
    if (parsedBase == null || parsedBase.host.trim().isEmpty) {
      throw const ModelCatalogException(
        'Enter a valid http:// or https:// API Base URL.',
      );
    }
    if (isPlaceholderLanHost(parsedBase.host)) {
      throw const ModelCatalogException(
        'Replace ".X" in the Local Server URL with your server LAN IP before fetching models.',
      );
    }

    final cleanKey = normalizeApiKey(apiKey);
    final secrets = <String>[if (cleanKey.isNotEmpty) cleanKey];
    final isOpenRouter = isOpenRouterBaseUrl(normalizedBase);
    final endpointPath =
        (isOpenRouter && cleanKey.isNotEmpty) ? '/models/user' : '/models';
    final requestUri = Uri.parse('$normalizedBase$endpointPath');

    final headers = <String, String>{
      'Accept': 'application/json',
      'HTTP-Referer': attributionReferer,
      'X-Title': attributionTitle,
      if (cleanKey.isNotEmpty) 'Authorization': 'Bearer $cleanKey',
    };

    final stopwatch = Stopwatch()..start();
    final client = _httpClientFactory();
    try {
      final response = await client
          .get(requestUri, headers: headers)
          .timeout(requestTimeout);
      stopwatch.stop();

      final bodyText = utf8.decode(response.bodyBytes, allowMalformed: true);

      if (response.statusCode != 200) {
        final rawSummary = extractApiErrorMessage(bodyText);
        final details = rawSummary.isEmpty
            ? null
            : _scrubAndTruncate(rawSummary, secrets);
        final exception = _classifyHttpError(
          statusCode: response.statusCode,
          details: details,
          retryAfterHeader: response.headers['retry-after'],
        );
        developer.log(
          'Catalog fetch failed [host=${parsedBase.host}, endpoint=$endpointPath, '
          'auth=${cleanKey.isNotEmpty ? 'keyed' : 'anonymous'}, '
          'status=${response.statusCode}, ms=${stopwatch.elapsedMilliseconds}]: '
          '${details ?? exception.message}',
          name: 'ModelCatalogService',
        );
        throw exception;
      }

      final dynamic decoded;
      try {
        decoded = jsonDecode(bodyText);
      } catch (e) {
        final scrubbed = _scrubAndTruncate(e.toString(), secrets);
        throw ModelCatalogException(
          'Invalid model catalog JSON from provider.',
          statusCode: response.statusCode,
          details: scrubbed,
        );
      }

      final List<dynamic> rawItems;
      if (decoded is Map && decoded['data'] is List) {
        rawItems = decoded['data'] as List<dynamic>;
      } else if (decoded is List) {
        rawItems = decoded;
      } else {
        throw ModelCatalogException(
          'Unexpected model catalog format from provider.',
          statusCode: response.statusCode,
        );
      }

      final result = parseCatalogItems(
        rawItems,
        isNvidia: isNvidiaBaseUrl(normalizedBase),
        sourceEndpoint: endpointPath,
      );

      developer.log(
        'Catalog fetch ok [host=${parsedBase.host}, endpoint=$endpointPath, '
        'auth=${cleanKey.isNotEmpty ? 'keyed' : 'anonymous'}, '
        'status=200, ms=${stopwatch.elapsedMilliseconds}, count=${result.models.length}]',
        name: 'ModelCatalogService',
      );
      return result;
    } on ModelCatalogException {
      rethrow;
    } on TimeoutException {
      stopwatch.stop();
      developer.log(
        'Catalog fetch timeout [host=${parsedBase.host}, endpoint=$endpointPath, '
        'ms=${stopwatch.elapsedMilliseconds}]',
        name: 'ModelCatalogService',
      );
      throw const ModelCatalogException(
        'Model catalog request timed out after 15s.',
      );
    } catch (e) {
      stopwatch.stop();
      final details = _scrubAndTruncate(e.toString(), secrets);
      developer.log(
        'Catalog fetch network error [host=${parsedBase.host}, endpoint=$endpointPath, '
        'ms=${stopwatch.elapsedMilliseconds}]: $details',
        name: 'ModelCatalogService',
      );
      throw ModelCatalogException(
        'Network error fetching models: $details',
        details: details,
      );
    } finally {
      client.close();
    }
  }

  static ModelCatalogException _classifyHttpError({
    required int statusCode,
    String? details,
    String? retryAfterHeader,
  }) {
    final suffix = (details != null && details.isNotEmpty) ? ' $details' : '';
    switch (statusCode) {
      case 401:
        return ModelCatalogException(
          'Invalid or expired API key (401). Check your key or clear it to browse public models.',
          statusCode: statusCode,
          details: details,
        );
      case 402:
        return ModelCatalogException(
          'Insufficient credits or account spend limit reached (402).$suffix',
          statusCode: statusCode,
          details: details,
        );
      case 403:
        return ModelCatalogException(
          'Access forbidden by provider (403).$suffix',
          statusCode: statusCode,
          details: details,
        );
      case 404:
        return ModelCatalogException(
          'Model catalog endpoint not found (404). Verify Base URL.',
          statusCode: statusCode,
          details: details,
        );
      case 429:
        final retryAfter = int.tryParse(retryAfterHeader?.trim() ?? '');
        final retryNote = (retryAfter != null && retryAfter > 0)
            ? ' Retry in ${retryAfter}s.'
            : ' Retry shortly.';
        return ModelCatalogException(
          'Rate limited by provider (429).$retryNote',
          statusCode: statusCode,
          details: details,
        );
      default:
        if (statusCode >= 500) {
          return ModelCatalogException(
            'Provider server error ($statusCode). Try again shortly.',
            statusCode: statusCode,
            details: details,
          );
        }
        return ModelCatalogException(
          'API error ($statusCode): ${details ?? 'Request failed.'}',
          statusCode: statusCode,
          details: details,
        );
    }
  }

  /// Projects raw `/models` JSON items into compact [AiModelInfo] entries.
  static ModelCatalogResult parseCatalogItems(
    List<dynamic> rawItems, {
    bool isNvidia = false,
    String sourceEndpoint = '/models',
  }) {
    final rawById = <String, Map<String, dynamic>>{};
    final orderedIds = <String>[];

    for (final item in rawItems) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final id = JsonHelpers.asOptionalText(map['id']);
      if (id == null) continue;
      if (!rawById.containsKey(id)) {
        orderedIds.add(id);
      }
      rawById[id] = map;
    }

    final Iterable<String> targetIds;
    if (isNvidia) {
      final available = orderedIds.toSet();
      targetIds = AiProviderPreset.nvidiaFreeChatModels.where(
        available.contains,
      );
    } else {
      orderedIds.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      targetIds = orderedIds;
    }

    var hasPricingMetadata = false;
    var hasContextMetadata = false;
    var hasReasoningMetadata = false;
    final projected = <AiModelInfo>[];

    for (final id in targetIds) {
      final m = rawById[id]!;
      final name = JsonHelpers.asOptionalText(m['name']) ?? id;

      final rawCtx = JsonHelpers.asInt(
        m['context_length'] ?? m['context_window'],
        fallback: 0,
      );
      final contextLength = rawCtx > 0 ? rawCtx : null;
      if (contextLength != null) {
        hasContextMetadata = true;
      }

      final hasSupportedParams = m['supported_parameters'] is List;
      if (hasSupportedParams) {
        hasReasoningMetadata = true;
      }
      final supportsReasoning = hasSupportedParams
          ? _supportedParamsIncludeReasoning(m['supported_parameters']) ||
              id == AiProviderPreset.openRouterDefaultModel ||
              id == AiProviderPreset.nvidiaDefaultModel
          : inferReasoningFromId(id);

      final isNvidiaVerifiedFree = isNvidia;
      final rawPricing = m['pricing'];
      final hasPricingMap = rawPricing is Map;
      if (hasPricingMap) {
        hasPricingMetadata = true;
      }

      final pricing = _parsePricing(
        rawPricing is Map ? Map<String, dynamic>.from(rawPricing) : null,
        id: id,
        isNvidiaVerifiedFree: isNvidiaVerifiedFree,
      );

      projected.add(
        AiModelInfo(
          id: id,
          name: name,
          pricingTier: pricing.tier,
          promptPricePerMillion: pricing.promptPerMillion,
          completionPricePerMillion: pricing.completionPerMillion,
          contextLength: contextLength,
          supportsReasoning: supportsReasoning,
          isNvidiaVerifiedFree: isNvidiaVerifiedFree,
        ),
      );
    }

    return ModelCatalogResult(
      models: List<AiModelInfo>.unmodifiable(projected),
      hasPricingMetadata: hasPricingMetadata,
      hasContextMetadata: hasContextMetadata,
      hasReasoningMetadata: hasReasoningMetadata,
      sourceEndpoint: sourceEndpoint,
    );
  }

  static bool _supportedParamsIncludeReasoning(dynamic rawSupportedParams) {
    final params = JsonHelpers.asStringList(rawSupportedParams);
    for (final param in params) {
      final lower = param.toLowerCase();
      if (lower == 'reasoning' || lower == 'include_reasoning') {
        return true;
      }
    }
    return false;
  }

  static _ParsedPricing _parsePricing(
    Map<String, dynamic>? pricingMap, {
    required String id,
    required bool isNvidiaVerifiedFree,
  }) {
    final isKnownFreeId = isNvidiaVerifiedFree ||
        id == AiProviderPreset.openRouterDefaultModel ||
        id.toLowerCase().endsWith(':free');

    if (pricingMap == null) {
      return isKnownFreeId
          ? const _ParsedPricing(
              tier: ModelPricingTier.free,
              promptPerMillion: 0,
              completionPerMillion: 0,
            )
          : const _ParsedPricing(tier: ModelPricingTier.unknown);
    }

    final prompt = _parseNumber(pricingMap['prompt']);
    final completion = _parseNumber(pricingMap['completion']);
    final request = _parseNumber(pricingMap['request']);
    final image = _parseNumber(pricingMap['image']);

    for (final fee in [prompt, completion, request, image]) {
      if (fee != null && fee < 0) {
        return const _ParsedPricing(tier: ModelPricingTier.dynamic);
      }
    }

    if (prompt == null && completion == null) {
      return isKnownFreeId
          ? const _ParsedPricing(
              tier: ModelPricingTier.free,
              promptPerMillion: 0,
              completionPerMillion: 0,
            )
          : const _ParsedPricing(tier: ModelPricingTier.unknown);
    }

    final p = prompt ?? 0;
    final c = completion ?? 0;
    final r = request ?? 0;
    final img = image ?? 0;

    if (p == 0 && c == 0 && r == 0 && img == 0) {
      return const _ParsedPricing(
        tier: ModelPricingTier.free,
        promptPerMillion: 0,
        completionPerMillion: 0,
      );
    }

    return _ParsedPricing(
      tier: ModelPricingTier.paid,
      promptPerMillion: p * 1000000,
      completionPerMillion: c * 1000000,
    );
  }

  static double? _parseNumber(dynamic value) {
    if (value == null) return null;
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim());
    return null;
  }

  /// Filters [catalog] by search query and active chips, then applies [sort].
  static List<AiModelInfo> filterAndSort(
    ModelCatalogResult catalog, {
    String query = '',
    bool freeOnly = false,
    bool reasoningOnly = false,
    ModelLookupSort sort = ModelLookupSort.alphabetical,
    bool preserveInputOrder = false,
  }) {
    final trimmedQuery = query.trim().toLowerCase();
    final filtered = catalog.models.where((model) {
      if (freeOnly && model.pricingTier != ModelPricingTier.free) {
        return false;
      }
      if (reasoningOnly && !model.supportsReasoning) {
        return false;
      }
      if (trimmedQuery.isNotEmpty) {
        final matchesId = model.id.toLowerCase().contains(trimmedQuery);
        final matchesName = model.name.toLowerCase().contains(trimmedQuery);
        if (!matchesId && !matchesName) {
          return false;
        }
      }
      return true;
    }).toList();

    if (preserveInputOrder && sort == ModelLookupSort.priceAsc) {
      return filtered;
    }

    filtered.sort((a, b) {
      switch (sort) {
        case ModelLookupSort.priceAsc:
          final tierCompare = _priceTierOrder(a.pricingTier)
              .compareTo(_priceTierOrder(b.pricingTier));
          if (tierCompare != 0) return tierCompare;
          if (a.pricingTier == ModelPricingTier.paid) {
            final priceCompare = a.combinedSortPricePerMillion
                .compareTo(b.combinedSortPricePerMillion);
            if (priceCompare != 0) return priceCompare;
          }
          return a.id.toLowerCase().compareTo(b.id.toLowerCase());
        case ModelLookupSort.largestContext:
          final aCtx = a.contextLength;
          final bCtx = b.contextLength;
          if (aCtx == null && bCtx == null) {
            return a.id.toLowerCase().compareTo(b.id.toLowerCase());
          }
          if (aCtx == null) return 1;
          if (bCtx == null) return -1;
          final ctxCompare = bCtx.compareTo(aCtx);
          if (ctxCompare != 0) return ctxCompare;
          return a.id.toLowerCase().compareTo(b.id.toLowerCase());
        case ModelLookupSort.alphabetical:
          return a.id.toLowerCase().compareTo(b.id.toLowerCase());
      }
    });

    return filtered;
  }

  static int _priceTierOrder(ModelPricingTier tier) {
    switch (tier) {
      case ModelPricingTier.free:
        return 0;
      case ModelPricingTier.paid:
        return 1;
      case ModelPricingTier.dynamic:
        return 2;
      case ModelPricingTier.unknown:
        return 3;
    }
  }
}

class _ParsedPricing {
  final ModelPricingTier tier;
  final double? promptPerMillion;
  final double? completionPerMillion;

  const _ParsedPricing({
    required this.tier,
    this.promptPerMillion,
    this.completionPerMillion,
  });
}
