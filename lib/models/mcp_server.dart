import '../utils/json_helpers.dart';

enum McpTransportMode {
  auto('auto', 'Auto'),
  streamableHttp('streamableHttp', 'Streamable HTTP'),
  sse('sse', 'Legacy SSE');

  final String storageValue;
  final String label;

  const McpTransportMode(this.storageValue, this.label);

  static McpTransportMode fromStorage(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final mode in values) {
      if (mode.storageValue.toLowerCase() == norm) return mode;
    }
    return McpTransportMode.auto;
  }
}

enum McpAuthType {
  none('none', 'None'),
  bearer('bearer', 'Bearer Token'),
  basic('basic', 'Basic Auth'),
  apiKey('apiKey', 'API Key Header'),
  customHeaders('customHeaders', 'Custom Headers');

  final String storageValue;
  final String label;

  const McpAuthType(this.storageValue, this.label);

  static McpAuthType fromStorage(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final type in values) {
      if (type.storageValue.toLowerCase() == norm) return type;
    }
    return McpAuthType.none;
  }
}

enum McpInteractivePolicy {
  autoAllow('autoAllow', 'Auto-Allow'),
  askHuman('askHuman', 'Ask Human');

  final String storageValue;
  final String label;

  const McpInteractivePolicy(this.storageValue, this.label);

  static McpInteractivePolicy fromStorage(
    String? raw, {
    McpInteractivePolicy fallback = McpInteractivePolicy.askHuman,
  }) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final policy in values) {
      if (policy.storageValue.toLowerCase() == norm) return policy;
    }
    return fallback;
  }
}

enum McpPersonaScopeMode {
  inheritGlobal('inheritGlobal', 'Inherit Global Servers'),
  custom('custom', 'Custom Server / Tool Scope'),
  none('none', 'Disabled (Opt-Out)');

  final String storageValue;
  final String label;

  const McpPersonaScopeMode(this.storageValue, this.label);

  static McpPersonaScopeMode fromStorage(String? raw) {
    final norm = (raw ?? '').trim().toLowerCase();
    for (final mode in values) {
      if (mode.storageValue.toLowerCase() == norm) return mode;
    }
    return McpPersonaScopeMode.inheritGlobal;
  }
}

enum McpServerStatus {
  disabled('disabled', 'Disabled'),
  idleCached('idleCached', 'Idle / Cached'),
  connected('connected', 'Connected'),
  authError('authError', 'Auth Error'),
  unreachable('unreachable', 'Unreachable');

  final String storageValue;
  final String label;

  const McpServerStatus(this.storageValue, this.label);
}

enum McpErrorKind {
  unreachable('unreachable'),
  timeout('timeout'),
  tlsUntrusted('tlsUntrusted'),
  authRequired('authRequired'),
  forbidden('forbidden'),
  protocolError('protocolError'),
  toolError('toolError'),
  cancelled('cancelled');

  final String storageValue;

  const McpErrorKind(this.storageValue);

  static McpErrorKind? fromStorage(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final norm = raw.trim().toLowerCase();
    for (final kind in values) {
      if (kind.storageValue.toLowerCase() == norm) return kind;
    }
    return null;
  }
}

class McpCancelToken {
  bool _cancelled = false;
  String? _reason;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;
  String? get reason => _reason;

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel([String? reason]) {
    if (_cancelled) return;
    _cancelled = true;
    _reason = reason;
    final snapshot = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final listener in snapshot) {
      try {
        listener();
      } catch (_) {}
    }
  }
}

class McpClientException implements Exception {
  final String serverSlug;
  final McpErrorKind kind;
  final String message;
  final int? httpStatus;
  final int? jsonRpcCode;

  const McpClientException({
    required this.serverSlug,
    required this.kind,
    required this.message,
    this.httpStatus,
    this.jsonRpcCode,
  });

  @override
  String toString() {
    final parts = <String>[
      'MCP[$serverSlug/${kind.storageValue}]',
      if (httpStatus != null) 'HTTP $httpStatus',
      if (jsonRpcCode != null) 'RPC $jsonRpcCode',
    ];
    return '${parts.join(' ')}: $message';
  }
}

class McpToolAnnotations {
  final String? title;
  final bool? readOnlyHint;
  final bool? destructiveHint;
  final bool? idempotentHint;
  final bool? openWorldHint;

  const McpToolAnnotations({
    this.title,
    this.readOnlyHint,
    this.destructiveHint,
    this.idempotentHint,
    this.openWorldHint,
  });

  factory McpToolAnnotations.fromJson(Map<String, dynamic> json) {
    return McpToolAnnotations(
      title: JsonHelpers.asOptionalText(json['title']),
      readOnlyHint:
          json['readOnlyHint'] is bool ? json['readOnlyHint'] as bool : null,
      destructiveHint: json['destructiveHint'] is bool
          ? json['destructiveHint'] as bool
          : null,
      idempotentHint: json['idempotentHint'] is bool
          ? json['idempotentHint'] as bool
          : null,
      openWorldHint:
          json['openWorldHint'] is bool ? json['openWorldHint'] as bool : null,
    );
  }

  Map<String, dynamic> toJson() => {
        if (title != null) 'title': title,
        if (readOnlyHint != null) 'readOnlyHint': readOnlyHint,
        if (destructiveHint != null) 'destructiveHint': destructiveHint,
        if (idempotentHint != null) 'idempotentHint': idempotentHint,
        if (openWorldHint != null) 'openWorldHint': openWorldHint,
      };
}

class McpToolDescriptor {
  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
  final McpToolAnnotations annotations;

  const McpToolDescriptor({
    required this.name,
    this.description = '',
    this.inputSchema = const {'type': 'object'},
    this.annotations = const McpToolAnnotations(),
  });

  factory McpToolDescriptor.fromJson(Map<String, dynamic> json) {
    final rawSchema = json['inputSchema'] ?? json['input_schema'];
    final rawAnnotations = json['annotations'];
    return McpToolDescriptor(
      name: JsonHelpers.asString(json['name'])?.trim() ?? '',
      description: JsonHelpers.asString(json['description']) ?? '',
      inputSchema: rawSchema is Map
          ? Map<String, dynamic>.from(rawSchema)
          : const {'type': 'object'},
      annotations: rawAnnotations is Map
          ? McpToolAnnotations.fromJson(
              Map<String, dynamic>.from(rawAnnotations),
            )
          : const McpToolAnnotations(),
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        if (description.isNotEmpty) 'description': description,
        'inputSchema': inputSchema,
        if (annotations.toJson().isNotEmpty)
          'annotations': annotations.toJson(),
      };
}

class McpResourceDescriptor {
  final String uri;
  final String name;
  final String description;
  final String? mimeType;

  const McpResourceDescriptor({
    required this.uri,
    required this.name,
    this.description = '',
    this.mimeType,
  });

  factory McpResourceDescriptor.fromJson(Map<String, dynamic> json) {
    return McpResourceDescriptor(
      uri: JsonHelpers.asString(json['uri'])?.trim() ?? '',
      name: JsonHelpers.asString(json['name'])?.trim() ?? '',
      description: JsonHelpers.asString(json['description']) ?? '',
      mimeType: JsonHelpers.asOptionalText(json['mimeType'] ?? json['mime_type']),
    );
  }

  Map<String, dynamic> toJson() => {
        'uri': uri,
        'name': name,
        if (description.isNotEmpty) 'description': description,
        if (mimeType != null) 'mimeType': mimeType,
      };
}

class McpResourceTemplateDescriptor {
  final String uriTemplate;
  final String name;
  final String description;
  final String? mimeType;

  const McpResourceTemplateDescriptor({
    required this.uriTemplate,
    required this.name,
    this.description = '',
    this.mimeType,
  });

  factory McpResourceTemplateDescriptor.fromJson(Map<String, dynamic> json) {
    return McpResourceTemplateDescriptor(
      uriTemplate:
          JsonHelpers.asString(json['uriTemplate'] ?? json['uri_template'])
                  ?.trim() ??
              '',
      name: JsonHelpers.asString(json['name'])?.trim() ?? '',
      description: JsonHelpers.asString(json['description']) ?? '',
      mimeType: JsonHelpers.asOptionalText(json['mimeType'] ?? json['mime_type']),
    );
  }

  Map<String, dynamic> toJson() => {
        'uriTemplate': uriTemplate,
        'name': name,
        if (description.isNotEmpty) 'description': description,
        if (mimeType != null) 'mimeType': mimeType,
      };
}

class McpPromptArgument {
  final String name;
  final String description;
  final bool required;

  const McpPromptArgument({
    required this.name,
    this.description = '',
    this.required = false,
  });

  factory McpPromptArgument.fromJson(Map<String, dynamic> json) {
    return McpPromptArgument(
      name: JsonHelpers.asString(json['name'])?.trim() ?? '',
      description: JsonHelpers.asString(json['description']) ?? '',
      required: JsonHelpers.asBool(json['required'], fallback: false),
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        if (description.isNotEmpty) 'description': description,
        'required': required,
      };
}

class McpPromptDescriptor {
  final String name;
  final String description;
  final List<McpPromptArgument> arguments;

  const McpPromptDescriptor({
    required this.name,
    this.description = '',
    this.arguments = const [],
  });

  factory McpPromptDescriptor.fromJson(Map<String, dynamic> json) {
    final rawArgs = json['arguments'];
    final args = rawArgs is List
        ? rawArgs
            .whereType<Map>()
            .map((a) => McpPromptArgument.fromJson(Map<String, dynamic>.from(a)))
            .where((a) => a.name.isNotEmpty)
            .toList()
        : const <McpPromptArgument>[];
    return McpPromptDescriptor(
      name: JsonHelpers.asString(json['name'])?.trim() ?? '',
      description: JsonHelpers.asString(json['description']) ?? '',
      arguments: args,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        if (description.isNotEmpty) 'description': description,
        if (arguments.isNotEmpty)
          'arguments': arguments.map((a) => a.toJson()).toList(),
      };
}

class McpToolRequirement {
  final String serverSlug;
  final String serverName;
  final String toolName;
  final String sourceType; // 'skill' | 'persona'
  final String sourceId;
  final String sourceName;

  const McpToolRequirement({
    required this.serverSlug,
    required this.serverName,
    required this.toolName,
    required this.sourceType,
    required this.sourceId,
    this.sourceName = '',
  });

  factory McpToolRequirement.fromJson(Map<String, dynamic> json) {
    return McpToolRequirement(
      serverSlug: JsonHelpers.asString(json['server_slug'])?.trim() ?? '',
      serverName: JsonHelpers.asString(json['server_name'])?.trim() ?? '',
      toolName: JsonHelpers.asString(json['tool_name'])?.trim() ?? '',
      sourceType: JsonHelpers.asString(json['source_type'])?.trim() ?? 'skill',
      sourceId: JsonHelpers.asString(json['source_id'])?.trim() ?? '',
      sourceName: JsonHelpers.asString(json['source_name'])?.trim() ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'server_slug': serverSlug,
        'server_name': serverName,
        'tool_name': toolName,
        'source_type': sourceType,
        'source_id': sourceId,
        if (sourceName.isNotEmpty) 'source_name': sourceName,
      };
}

class McpServerSecrets {
  final String? bearerToken;
  final String? basicUsername;
  final String? basicPassword;
  final String? apiKey;
  final Map<String, String> customHeaders;

  const McpServerSecrets({
    this.bearerToken,
    this.basicUsername,
    this.basicPassword,
    this.apiKey,
    this.customHeaders = const {},
  });

  bool get isEmpty =>
      (bearerToken == null || bearerToken!.isEmpty) &&
      (basicUsername == null || basicUsername!.isEmpty) &&
      (basicPassword == null || basicPassword!.isEmpty) &&
      (apiKey == null || apiKey!.isEmpty) &&
      customHeaders.isEmpty;

  factory McpServerSecrets.fromJson(Map<String, dynamic> json) {
    final rawHeaders = json['custom_headers'];
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        final k = entry.key.toString().trim();
        final v = entry.value?.toString() ?? '';
        if (k.isNotEmpty && v.isNotEmpty) {
          headers[k] = v;
        }
      }
    }
    return McpServerSecrets(
      bearerToken: JsonHelpers.asOptionalText(json['bearer_token']),
      basicUsername: JsonHelpers.asOptionalText(json['basic_username']),
      basicPassword: JsonHelpers.asString(json['basic_password']),
      apiKey: JsonHelpers.asOptionalText(json['api_key']),
      customHeaders: headers,
    );
  }

  Map<String, dynamic> toJson() => {
        if (bearerToken != null && bearerToken!.isNotEmpty)
          'bearer_token': bearerToken,
        if (basicUsername != null && basicUsername!.isNotEmpty)
          'basic_username': basicUsername,
        if (basicPassword != null && basicPassword!.isNotEmpty)
          'basic_password': basicPassword,
        if (apiKey != null && apiKey!.isNotEmpty) 'api_key': apiKey,
        if (customHeaders.isNotEmpty) 'custom_headers': customHeaders,
      };

  McpServerSecrets copyWith({
    String? bearerToken,
    bool clearBearer = false,
    String? basicUsername,
    String? basicPassword,
    bool clearBasic = false,
    String? apiKey,
    bool clearApiKey = false,
    Map<String, String>? customHeaders,
    bool clearCustomHeaders = false,
  }) {
    return McpServerSecrets(
      bearerToken: clearBearer ? null : (bearerToken ?? this.bearerToken),
      basicUsername: clearBasic ? null : (basicUsername ?? this.basicUsername),
      basicPassword: clearBasic ? null : (basicPassword ?? this.basicPassword),
      apiKey: clearApiKey ? null : (apiKey ?? this.apiKey),
      customHeaders:
          clearCustomHeaders ? const {} : (customHeaders ?? this.customHeaders),
    );
  }
}

class McpUrlValidationResult {
  final bool isValid;
  final Uri? uri;
  final bool isLocalHttp;
  final String? error;

  const McpUrlValidationResult({
    required this.isValid,
    this.uri,
    this.isLocalHttp = false,
    this.error,
  });
}

class McpEffectiveToolPolicy {
  final McpInteractivePolicy interactivePolicy;
  final bool allowInBackground;

  const McpEffectiveToolPolicy({
    required this.interactivePolicy,
    required this.allowInBackground,
  });
}

class McpServerConfig {
  final String id;
  final String name;
  final String slug;
  final String url;
  final McpTransportMode transport;
  final McpAuthType authType;
  final String? apiKeyHeaderName;
  final Map<String, String> nonSecretHeaders;
  final bool exposeGlobally;
  final bool trustSelfSignedCert;
  final bool isEnabled;
  final List<McpToolDescriptor> cachedTools;
  final List<McpResourceDescriptor> cachedResources;
  final List<McpResourceTemplateDescriptor> cachedResourceTemplates;
  final List<McpPromptDescriptor> cachedPrompts;
  final DateTime? lastConnectedAt;
  final String? lastConnectionError;
  final McpErrorKind? lastErrorKind;
  final McpInteractivePolicy defaultToolPolicy;
  final Map<String, McpInteractivePolicy> perToolPolicies;
  final Set<String> disabledToolNames;
  final Map<String, bool> perToolAllowInBackground;

  const McpServerConfig({
    required this.id,
    required this.name,
    required this.slug,
    required this.url,
    this.transport = McpTransportMode.auto,
    this.authType = McpAuthType.none,
    this.apiKeyHeaderName,
    this.nonSecretHeaders = const {},
    this.exposeGlobally = false,
    this.trustSelfSignedCert = false,
    this.isEnabled = true,
    this.cachedTools = const [],
    this.cachedResources = const [],
    this.cachedResourceTemplates = const [],
    this.cachedPrompts = const [],
    this.lastConnectedAt,
    this.lastConnectionError,
    this.lastErrorKind,
    this.defaultToolPolicy = McpInteractivePolicy.askHuman,
    this.perToolPolicies = const {},
    this.disabledToolNames = const {},
    this.perToolAllowInBackground = const {},
  });

  bool get isInsecureLocalHttp {
    final res = validateUrl(url);
    return res.isValid && res.isLocalHttp;
  }

  McpServerStatus computeStatus({bool isLiveSessionActive = false}) {
    if (!isEnabled) return McpServerStatus.disabled;
    if (lastErrorKind == McpErrorKind.authRequired ||
        lastErrorKind == McpErrorKind.forbidden) {
      return McpServerStatus.authError;
    }
    if (lastConnectionError != null && lastConnectionError!.trim().isNotEmpty) {
      return McpServerStatus.unreachable;
    }
    if (isLiveSessionActive || lastConnectedAt != null) {
      return McpServerStatus.connected;
    }
    return McpServerStatus.idleCached;
  }

  McpEffectiveToolPolicy effectivePolicyFor(McpToolDescriptor tool) {
    final ann = tool.annotations;
    final bool annAutoAllowed = ann.readOnlyHint == true &&
        ann.destructiveHint != true &&
        ann.openWorldHint != true;

    final McpInteractivePolicy defaultInteractive = annAutoAllowed
        ? McpInteractivePolicy.autoAllow
        : defaultToolPolicy;

    final interactive = perToolPolicies[tool.name] ?? defaultInteractive;
    final allowBg = perToolAllowInBackground[tool.name] ?? annAutoAllowed;

    return McpEffectiveToolPolicy(
      interactivePolicy: interactive,
      allowInBackground: allowBg,
    );
  }

  static McpUrlValidationResult validateUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return const McpUrlValidationResult(
        isValid: false,
        error: 'Server URL is required.',
      );
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.trim().isEmpty) {
      return const McpUrlValidationResult(
        isValid: false,
        error: 'Enter a valid http:// or https:// URL.',
      );
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') {
      return const McpUrlValidationResult(
        isValid: false,
        error: 'Only https:// or LAN/Tailscale http:// URLs are supported.',
      );
    }
    if (uri.userInfo.isNotEmpty) {
      return const McpUrlValidationResult(
        isValid: false,
        error: 'URL must not contain embedded user:password credentials.',
      );
    }

    final isLocalHost = isLanOrTailscaleHost(uri.host);
    if (scheme == 'http' && !isLocalHost) {
      return const McpUrlValidationResult(
        isValid: false,
        error:
            'Plain http:// is restricted to local, LAN (RFC1918), or Tailscale hosts. Use https:// for public endpoints.',
      );
    }

    return McpUrlValidationResult(
      isValid: true,
      uri: uri,
      isLocalHttp: scheme == 'http' && isLocalHost,
    );
  }

  static bool isLanOrTailscaleHost(String rawHost) {
    var host = rawHost.trim().toLowerCase();
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    if (host.isEmpty) return false;
    if (host == 'localhost' ||
        host.endsWith('.local') ||
        host.endsWith('.ts.net') ||
        host == '::1' ||
        host == '0:0:0:0:0:0:0:1') {
      return true;
    }
    if (host.startsWith('fc') ||
        host.startsWith('fd') ||
        host.startsWith('fe80:')) {
      return true;
    }
    final parts = host.split('.');
    if (parts.length == 4) {
      final octets = parts.map(int.tryParse).toList();
      if (octets.every((o) => o != null && o >= 0 && o <= 255)) {
        final b0 = octets[0]!;
        final b1 = octets[1]!;
        if (b0 == 127) return true; // 127.0.0.0/8 loopback
        if (b0 == 10) return true; // 10.0.0.0/8 RFC1918
        if (b0 == 172 && b1 >= 16 && b1 <= 31) return true; // 172.16.0.0/12
        if (b0 == 192 && b1 == 168) return true; // 192.168.0.0/16
        if (b0 == 100 && b1 >= 64 && b1 <= 127) {
          return true; // 100.64.0.0/10 Tailscale CGNAT
        }
        if (b0 == 169 && b1 == 254) return true; // link-local
      }
    }
    return false;
  }

  static int normalizedPort(Uri uri) {
    if (uri.hasPort) return uri.port;
    return uri.scheme.toLowerCase() == 'https' ? 443 : 80;
  }

  factory McpServerConfig.fromJson(Map<String, dynamic> json) {
    final rawNonSecret = json['non_secret_headers'];
    final nonSecret = <String, String>{};
    if (rawNonSecret is Map) {
      for (final e in rawNonSecret.entries) {
        final k = e.key.toString().trim();
        if (k.isNotEmpty) {
          nonSecret[k] = e.value?.toString() ?? '';
        }
      }
    }

    final rawPerTool = json['per_tool_policies'];
    final perTool = <String, McpInteractivePolicy>{};
    if (rawPerTool is Map) {
      for (final e in rawPerTool.entries) {
        final k = e.key.toString().trim();
        if (k.isNotEmpty) {
          perTool[k] = McpInteractivePolicy.fromStorage(e.value?.toString());
        }
      }
    }

    final rawBgMap = json['per_tool_allow_in_background'];
    final bgMap = <String, bool>{};
    if (rawBgMap is Map) {
      for (final e in rawBgMap.entries) {
        final k = e.key.toString().trim();
        if (k.isNotEmpty) {
          bgMap[k] = JsonHelpers.asBool(e.value, fallback: false);
        }
      }
    }

    final rawTools = json['cached_tools'];
    final rawResources = json['cached_resources'];
    final rawTemplates = json['cached_resource_templates'];
    final rawPrompts = json['cached_prompts'];

    final lastConnRaw = JsonHelpers.asOptionalText(json['last_connected_at']);

    return McpServerConfig(
      id: JsonHelpers.asOptionalText(json['id']) ?? '',
      name: JsonHelpers.asString(json['name'])?.trim() ?? 'MCP Server',
      slug: JsonHelpers.asString(json['slug'])?.trim() ?? '',
      url: JsonHelpers.asString(json['url'])?.trim() ?? '',
      transport: McpTransportMode.fromStorage(
        JsonHelpers.asOptionalText(json['transport']),
      ),
      authType: McpAuthType.fromStorage(
        JsonHelpers.asOptionalText(json['auth_type']),
      ),
      apiKeyHeaderName:
          JsonHelpers.asOptionalText(json['api_key_header_name']),
      nonSecretHeaders: nonSecret,
      exposeGlobally:
          JsonHelpers.asBool(json['expose_globally'], fallback: false),
      trustSelfSignedCert:
          JsonHelpers.asBool(json['trust_self_signed_cert'], fallback: false),
      isEnabled: JsonHelpers.asBool(json['is_enabled'], fallback: true),
      cachedTools: rawTools is List
          ? rawTools
              .whereType<Map>()
              .map((t) => McpToolDescriptor.fromJson(Map<String, dynamic>.from(t)))
              .where((t) => t.name.isNotEmpty)
              .toList()
          : const [],
      cachedResources: rawResources is List
          ? rawResources
              .whereType<Map>()
              .map(
                (r) => McpResourceDescriptor.fromJson(
                  Map<String, dynamic>.from(r),
                ),
              )
              .where((r) => r.uri.isNotEmpty)
              .toList()
          : const [],
      cachedResourceTemplates: rawTemplates is List
          ? rawTemplates
              .whereType<Map>()
              .map(
                (t) => McpResourceTemplateDescriptor.fromJson(
                  Map<String, dynamic>.from(t),
                ),
              )
              .where((t) => t.uriTemplate.isNotEmpty)
              .toList()
          : const [],
      cachedPrompts: rawPrompts is List
          ? rawPrompts
              .whereType<Map>()
              .map((p) => McpPromptDescriptor.fromJson(Map<String, dynamic>.from(p)))
              .where((p) => p.name.isNotEmpty)
              .toList()
          : const [],
      lastConnectedAt:
          lastConnRaw != null ? DateTime.tryParse(lastConnRaw) : null,
      lastConnectionError:
          JsonHelpers.asOptionalText(json['last_connection_error']),
      lastErrorKind: McpErrorKind.fromStorage(
        JsonHelpers.asOptionalText(json['last_error_kind']),
      ),
      defaultToolPolicy: McpInteractivePolicy.fromStorage(
        JsonHelpers.asOptionalText(json['default_tool_policy']),
      ),
      perToolPolicies: perTool,
      disabledToolNames:
          JsonHelpers.asStringList(json['disabled_tool_names']).toSet(),
      perToolAllowInBackground: bgMap,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'slug': slug,
        'url': url,
        'transport': transport.storageValue,
        'auth_type': authType.storageValue,
        if (apiKeyHeaderName != null && apiKeyHeaderName!.isNotEmpty)
          'api_key_header_name': apiKeyHeaderName,
        if (nonSecretHeaders.isNotEmpty) 'non_secret_headers': nonSecretHeaders,
        'expose_globally': exposeGlobally,
        'trust_self_signed_cert': trustSelfSignedCert,
        'is_enabled': isEnabled,
        'cached_tools': cachedTools.map((t) => t.toJson()).toList(),
        'cached_resources': cachedResources.map((r) => r.toJson()).toList(),
        'cached_resource_templates':
            cachedResourceTemplates.map((t) => t.toJson()).toList(),
        'cached_prompts': cachedPrompts.map((p) => p.toJson()).toList(),
        if (lastConnectedAt != null)
          'last_connected_at': lastConnectedAt!.toIso8601String(),
        if (lastConnectionError != null && lastConnectionError!.isNotEmpty)
          'last_connection_error': lastConnectionError,
        if (lastErrorKind != null)
          'last_error_kind': lastErrorKind!.storageValue,
        'default_tool_policy': defaultToolPolicy.storageValue,
        if (perToolPolicies.isNotEmpty)
          'per_tool_policies': {
            for (final e in perToolPolicies.entries) e.key: e.value.storageValue,
          },
        if (disabledToolNames.isNotEmpty)
          'disabled_tool_names': disabledToolNames.toList()..sort(),
        if (perToolAllowInBackground.isNotEmpty)
          'per_tool_allow_in_background': perToolAllowInBackground,
      };

  McpServerConfig copyWith({
    String? id,
    String? name,
    String? slug,
    String? url,
    McpTransportMode? transport,
    McpAuthType? authType,
    String? apiKeyHeaderName,
    bool clearApiKeyHeaderName = false,
    Map<String, String>? nonSecretHeaders,
    bool? exposeGlobally,
    bool? trustSelfSignedCert,
    bool? isEnabled,
    List<McpToolDescriptor>? cachedTools,
    List<McpResourceDescriptor>? cachedResources,
    List<McpResourceTemplateDescriptor>? cachedResourceTemplates,
    List<McpPromptDescriptor>? cachedPrompts,
    DateTime? lastConnectedAt,
    String? lastConnectionError,
    bool clearLastConnectionError = false,
    McpErrorKind? lastErrorKind,
    bool clearLastErrorKind = false,
    McpInteractivePolicy? defaultToolPolicy,
    Map<String, McpInteractivePolicy>? perToolPolicies,
    Set<String>? disabledToolNames,
    Map<String, bool>? perToolAllowInBackground,
  }) {
    return McpServerConfig(
      id: id ?? this.id,
      name: name ?? this.name,
      slug: slug ?? this.slug,
      url: url ?? this.url,
      transport: transport ?? this.transport,
      authType: authType ?? this.authType,
      apiKeyHeaderName: clearApiKeyHeaderName
          ? null
          : (apiKeyHeaderName ?? this.apiKeyHeaderName),
      nonSecretHeaders: nonSecretHeaders ?? this.nonSecretHeaders,
      exposeGlobally: exposeGlobally ?? this.exposeGlobally,
      trustSelfSignedCert: trustSelfSignedCert ?? this.trustSelfSignedCert,
      isEnabled: isEnabled ?? this.isEnabled,
      cachedTools: cachedTools ?? this.cachedTools,
      cachedResources: cachedResources ?? this.cachedResources,
      cachedResourceTemplates:
          cachedResourceTemplates ?? this.cachedResourceTemplates,
      cachedPrompts: cachedPrompts ?? this.cachedPrompts,
      lastConnectedAt: lastConnectedAt ?? this.lastConnectedAt,
      lastConnectionError: clearLastConnectionError
          ? null
          : (lastConnectionError ?? this.lastConnectionError),
      lastErrorKind:
          clearLastErrorKind ? null : (lastErrorKind ?? this.lastErrorKind),
      defaultToolPolicy: defaultToolPolicy ?? this.defaultToolPolicy,
      perToolPolicies: perToolPolicies ?? this.perToolPolicies,
      disabledToolNames: disabledToolNames ?? this.disabledToolNames,
      perToolAllowInBackground:
          perToolAllowInBackground ?? this.perToolAllowInBackground,
    );
  }
}
