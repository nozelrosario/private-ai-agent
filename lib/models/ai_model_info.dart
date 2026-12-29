/// Pricing classification for an AI model returned from a catalog endpoint.
enum ModelPricingTier { free, paid, dynamic, unknown }

/// Supported sort orders inside the shared model lookup bottom sheet.
enum ModelLookupSort { priceAsc, largestContext, alphabetical }

/// Canonical preset definitions shared across Onboarding and Settings.
class AiProviderPreset {
  final String id;
  final String label;
  final String baseUrl;
  final String defaultModel;
  final bool requiresApiKey;

  const AiProviderPreset({
    required this.id,
    required this.label,
    required this.baseUrl,
    required this.defaultModel,
    required this.requiresApiKey,
  });

  static const String defaultBaseUrl = 'https://api.deepseek.com';
  static const String defaultModelId = 'deepseek-chat';
  static const String openRouterBaseUrl = 'https://openrouter.ai/api/v1';
  static const String openRouterDefaultModel = 'openrouter/free';
  static const String nvidiaBaseUrl = 'https://integrate.api.nvidia.com/v1';
  static const String nvidiaDefaultModel = 'z-ai/glm-5.2';

  /// Free, general-purpose chat endpoints verified in NVIDIA's NIM catalog.
  /// The live /models response is intersected with this list so unavailable or
  /// non-chat models never appear in PrivateAgent's NVIDIA model picker.
  static const List<String> nvidiaFreeChatModels = [
    'z-ai/glm-5.2',
    'nvidia/nemotron-3-nano-30b-a3b',
    'nvidia/nemotron-3-super-120b-a12b',
    'nvidia/nemotron-3-ultra-550b-a55b',
    'nvidia/nvidia-nemotron-nano-9b-v2',
    'openai/gpt-oss-20b',
    'openai/gpt-oss-120b',
    'meta/llama-3.3-70b-instruct',
    'meta/llama-3.2-3b-instruct',
    'meta/llama-3.1-8b-instruct',
    'meta/llama-3.1-70b-instruct',
    'mistralai/mistral-nemotron',
    'deepseek-ai/deepseek-v4-flash',
    'deepseek-ai/deepseek-v4-pro',
  ];

  static const AiProviderPreset deepseek = AiProviderPreset(
    id: 'deepseek',
    label: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    defaultModel: 'deepseek-chat',
    requiresApiKey: true,
  );

  static const AiProviderPreset groq = AiProviderPreset(
    id: 'groq',
    label: 'Groq',
    baseUrl: 'https://api.groq.com/openai/v1',
    defaultModel: 'llama-3.3-70b-versatile',
    requiresApiKey: true,
  );

  static const AiProviderPreset openRouter = AiProviderPreset(
    id: 'openrouter',
    label: 'OpenRouter',
    baseUrl: openRouterBaseUrl,
    defaultModel: openRouterDefaultModel,
    requiresApiKey: true,
  );

  static const AiProviderPreset nvidia = AiProviderPreset(
    id: 'nvidia',
    label: 'NVIDIA',
    baseUrl: nvidiaBaseUrl,
    defaultModel: nvidiaDefaultModel,
    requiresApiKey: true,
  );

  static const AiProviderPreset ollamaLocal = AiProviderPreset(
    id: 'ollama',
    label: 'Ollama',
    baseUrl: 'http://10.0.2.2:11434/v1',
    defaultModel: 'gemma2',
    requiresApiKey: false,
  );

  static const AiProviderPreset ollamaLocalSettings = AiProviderPreset(
    id: 'ollama',
    label: 'Ollama (Local)',
    baseUrl: 'http://10.0.2.2:11434/v1',
    defaultModel: 'gemma2',
    requiresApiKey: false,
  );

  static const AiProviderPreset ollamaCloud = AiProviderPreset(
    id: 'ollama_cloud',
    label: 'Ollama Cloud',
    baseUrl: 'https://ollama.com/v1',
    defaultModel: 'gemma3:4b',
    requiresApiKey: true,
  );

  static const AiProviderPreset localOnboarding = AiProviderPreset(
    id: 'local',
    label: 'Local Server',
    baseUrl: 'http://10.0.2.2:1234/v1',
    defaultModel: 'qwen2.5-7b-instruct',
    requiresApiKey: false,
  );

  static const AiProviderPreset localSettings = AiProviderPreset(
    id: 'local',
    label: 'Local Server',
    baseUrl: 'http://192.168.1.X:8080/v1',
    defaultModel: '',
    requiresApiKey: false,
  );

  static const AiProviderPreset custom = AiProviderPreset(
    id: 'custom',
    label: 'Custom',
    baseUrl: '',
    defaultModel: '',
    requiresApiKey: true,
  );

  static const List<AiProviderPreset> onboardingPresets = [
    deepseek,
    groq,
    openRouter,
    nvidia,
    ollamaLocal,
    localOnboarding,
    custom,
  ];

  static const List<AiProviderPreset> settingsPresets = [
    localSettings,
    ollamaLocalSettings,
    ollamaCloud,
    deepseek,
    groq,
    nvidia,
    openRouter,
    custom,
  ];

  static AiProviderPreset byOnboardingId(String id) {
    for (final preset in onboardingPresets) {
      if (preset.id == id) return preset;
    }
    return custom;
  }

  static AiProviderPreset bySettingsId(String id) {
    for (final preset in settingsPresets) {
      if (preset.id == id) return preset;
    }
    return custom;
  }
}

/// Compact metadata projection for a single model returned by `/models` or `/models/user`.
class AiModelInfo {
  final String id;
  final String name;
  final ModelPricingTier pricingTier;
  final double? promptPricePerMillion;
  final double? completionPricePerMillion;
  final int? contextLength;
  final bool supportsReasoning;
  final bool isNvidiaVerifiedFree;

  const AiModelInfo({
    required this.id,
    required this.name,
    this.pricingTier = ModelPricingTier.unknown,
    this.promptPricePerMillion,
    this.completionPricePerMillion,
    this.contextLength,
    this.supportsReasoning = false,
    this.isNvidiaVerifiedFree = false,
  });

  bool get isFree => pricingTier == ModelPricingTier.free;

  double get combinedSortPricePerMillion {
    if (pricingTier == ModelPricingTier.free) return 0;
    if (pricingTier == ModelPricingTier.paid) {
      return (promptPricePerMillion ?? 0) + (completionPricePerMillion ?? 0);
    }
    return double.infinity;
  }

  /// Human-readable pricing pill label (`FREE`, `Dynamic`, `$in / $out / 1M`, or null).
  String? get formattedPriceLabel {
    switch (pricingTier) {
      case ModelPricingTier.free:
        return 'FREE';
      case ModelPricingTier.dynamic:
        return 'Dynamic';
      case ModelPricingTier.unknown:
        return null;
      case ModelPricingTier.paid:
        final promptStr = formatPricePerMillion(promptPricePerMillion ?? 0);
        final completionStr = formatPricePerMillion(
          completionPricePerMillion ?? 0,
        );
        return '$promptStr / $completionStr / 1M';
    }
  }

  /// Human-readable context window label (`128K ctx`, `1M ctx`, or null).
  String? get formattedContextLabel {
    final ctx = contextLength;
    if (ctx == null || ctx <= 0) return null;
    if (ctx >= 1000000) {
      if (ctx % 1048576 == 0) {
        return '${ctx ~/ 1048576}M ctx';
      }
      final millions = ctx / 1000000;
      final formatted = millions.toStringAsFixed(1);
      return '${formatted.endsWith('.0') ? formatted.substring(0, formatted.length - 2) : formatted}M ctx';
    }
    if (ctx >= 1000) {
      if (ctx % 1024 == 0) {
        return '${ctx ~/ 1024}K ctx';
      }
      return '${(ctx / 1000).round()}K ctx';
    }
    return '$ctx ctx';
  }

  /// Formats USD per 1M tokens without rounding ultra-cheap paid prices to `$0.00`.
  static String formatPricePerMillion(double usdPerMillion) {
    if (usdPerMillion <= 0) return r'$0';
    if (usdPerMillion < 0.0001) return r'<$0.0001';
    if (usdPerMillion < 0.01) {
      return '\$${_trimTrailingDecimals(usdPerMillion.toStringAsFixed(4))}';
    }
    if (usdPerMillion < 1.0) {
      return '\$${_trimTrailingDecimals(usdPerMillion.toStringAsFixed(3))}';
    }
    return '\$${usdPerMillion.toStringAsFixed(2)}';
  }

  static String _trimTrailingDecimals(String fixed) {
    var out = fixed;
    while (out.contains('.') && (out.endsWith('0') || out.endsWith('.'))) {
      final removeDot = out.endsWith('.');
      out = out.substring(0, out.length - 1);
      if (removeDot) break;
    }
    return out;
  }
}

/// Aggregated catalog payload plus capability flags derived strictly from payload fields.
class ModelCatalogResult {
  final List<AiModelInfo> models;
  final bool hasPricingMetadata;
  final bool hasContextMetadata;
  final bool hasReasoningMetadata;
  final String sourceEndpoint;

  const ModelCatalogResult({
    required this.models,
    this.hasPricingMetadata = false,
    this.hasContextMetadata = false,
    this.hasReasoningMetadata = false,
    this.sourceEndpoint = '/models',
  });

  const ModelCatalogResult.empty({this.sourceEndpoint = '/models'})
      : models = const [],
        hasPricingMetadata = false,
        hasContextMetadata = false,
        hasReasoningMetadata = false;

  factory ModelCatalogResult.fromIds(
    Iterable<String> ids, {
    String sourceEndpoint = 'stub',
  }) {
    final projected = ids
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .map((id) => AiModelInfo(id: id, name: id))
        .toList(growable: false);
    return ModelCatalogResult(
      models: projected,
      sourceEndpoint: sourceEndpoint,
    );
  }

  List<String> get modelIds =>
      models.map((m) => m.id).toList(growable: false);
}

/// Actionable exception surfaced on failed catalog discovery or key verification.
class ModelCatalogException implements Exception {
  final String message;
  final int? statusCode;
  final String? details;

  const ModelCatalogException(
    this.message, {
    this.statusCode,
    this.details,
  });

  @override
  String toString() => message;
}
