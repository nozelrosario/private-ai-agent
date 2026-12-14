import 'dart:convert';
import '../models/mcp_server.dart';

/// Parsed RFC 9110 / RFC 6750 WWW-Authenticate challenge metadata surfaced
/// on HTTP 401/403 responses (e.g. Bearer or MCP OAuth 2.1 protected resource).
class McpWwwAuthenticateInfo {
  final String scheme;
  final String? realm;
  final String? resourceMetadataUrl;
  final String? error;
  final String? errorDescription;

  const McpWwwAuthenticateInfo({
    required this.scheme,
    this.realm,
    this.resourceMetadataUrl,
    this.error,
    this.errorDescription,
  });

  bool get indicatesOAuth =>
      scheme.toLowerCase() == 'bearer' &&
      (resourceMetadataUrl != null || error != null);

  static McpWwwAuthenticateInfo? parse(String? rawHeader) {
    if (rawHeader == null || rawHeader.trim().isEmpty) return null;
    final trimmed = rawHeader.trim();
    final spaceIdx = trimmed.indexOf(' ');
    final scheme =
        spaceIdx < 0 ? trimmed : trimmed.substring(0, spaceIdx).trim();
    if (scheme.isEmpty) return null;

    String? realm;
    String? resourceMetadata;
    String? err;
    String? errDesc;

    if (spaceIdx >= 0) {
      final rest = trimmed.substring(spaceIdx + 1);
      final regex = RegExp(r'([a-zA-Z0-9_-]+)=("([^"]*)"|([^,\s]+))');
      for (final match in regex.allMatches(rest)) {
        final key = (match.group(1) ?? '').toLowerCase();
        final value = match.group(3) ?? match.group(4) ?? '';
        switch (key) {
          case 'realm':
            realm = value;
          case 'resource_metadata':
            resourceMetadata = value;
          case 'error':
            err = value;
          case 'error_description':
            errDesc = value;
        }
      }
    }

    return McpWwwAuthenticateInfo(
      scheme: scheme,
      realm: realm,
      resourceMetadataUrl: resourceMetadata,
      error: err,
      errorDescription: errDesc,
    );
  }
}

/// Pluggable authentication header provider for [McpClientService].
///
/// V1 provides [StaticMcpAuthProvider] (`none`, `bearer`, `basic`, `apiKey`,
/// `customHeaders`), while leaving a clean async interface seam for future
/// interactive OAuth 2.1 + PKCE token acquisition and rotation.
abstract class McpAuthProvider {
  Future<Map<String, String>> resolveHeaders(
    McpServerConfig server,
    Uri targetUri,
  );
}

typedef McpSecretsLookup = Future<McpServerSecrets> Function(String serverId);

class StaticMcpAuthProvider implements McpAuthProvider {
  static const Set<String> reservedProtocolHeaders = {
    'content-type',
    'accept',
    'mcp-session-id',
    'mcp-protocol-version',
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
  };

  final McpSecretsLookup _lookupSecrets;

  const StaticMcpAuthProvider(this._lookupSecrets);

  static String? validateHeaderName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return 'Header name cannot be empty.';
    if (trimmed.contains('\r') ||
        trimmed.contains('\n') ||
        trimmed.contains(':')) {
      return 'Header name contains invalid characters.';
    }
    if (reservedProtocolHeaders.contains(trimmed.toLowerCase())) {
      return 'Header "$trimmed" is reserved by MCP HTTP transport.';
    }
    return null;
  }

  static String? validateHeaderValue(String value) {
    if (value.contains('\r') || value.contains('\n')) {
      return 'Header value must not contain newline characters.';
    }
    return null;
  }

  @override
  Future<Map<String, String>> resolveHeaders(
    McpServerConfig server,
    Uri targetUri,
  ) async {
    final headers = <String, String>{};

    void putHeader(String key, String value) {
      if (validateHeaderName(key) != null) return;
      if (validateHeaderValue(value) != null) return;
      final existingKey = headers.keys.cast<String?>().firstWhere(
            (k) => k!.toLowerCase() == key.trim().toLowerCase(),
            orElse: () => null,
          );
      if (existingKey != null) {
        headers.remove(existingKey);
      }
      headers[key.trim()] = value;
    }

    // Apply non-secret headers first, then auth-specific secret headers so
    // dedicated auth types take precedence over non-secret defaults.
    for (final entry in server.nonSecretHeaders.entries) {
      putHeader(entry.key, entry.value);
    }

    if (server.authType == McpAuthType.none) {
      return headers;
    }

    final secrets = await _lookupSecrets(server.id);
    switch (server.authType) {
      case McpAuthType.none:
        break;
      case McpAuthType.bearer:
        final token = secrets.bearerToken?.trim() ?? '';
        if (token.isNotEmpty) {
          putHeader('Authorization', 'Bearer $token');
        }
      case McpAuthType.basic:
        final user = secrets.basicUsername ?? '';
        final pass = secrets.basicPassword ?? '';
        if (user.isNotEmpty || pass.isNotEmpty) {
          final encoded = base64Encode(utf8.encode('$user:$pass'));
          putHeader('Authorization', 'Basic $encoded');
        }
      case McpAuthType.apiKey:
        final headerName = (server.apiKeyHeaderName?.trim().isNotEmpty ?? false)
            ? server.apiKeyHeaderName!.trim()
            : 'X-API-Key';
        final keyVal = secrets.apiKey?.trim() ?? '';
        if (keyVal.isNotEmpty) {
          putHeader(headerName, keyVal);
        }
      case McpAuthType.customHeaders:
        for (final entry in secrets.customHeaders.entries) {
          if (entry.value.isNotEmpty) {
            putHeader(entry.key, entry.value);
          }
        }
    }

    return headers;
  }
}

/// Centralized secret scrubbing for MCP tokens/headers across HTTP errors,
/// HITL argument summaries, [TaskExecutor], [TaskHistoryLogger],
/// [PersonaMemoryService], [ActionHandler], and [AiService] logs.
class McpSecretRedactor {
  McpSecretRedactor._();

  static final RegExp _sensitiveArgKeyPattern = RegExp(
    r'(password|pass|token|secret|api_?key|auth|cookie|credential|bearer)',
    caseInsensitive: true,
  );

  static Iterable<String> Function()? _activeSecretsProvider;

  static void registerSecretsProvider(Iterable<String> Function() provider) {
    _activeSecretsProvider = provider;
  }

  static List<String> currentSecrets() {
    final provider = _activeSecretsProvider;
    if (provider == null) return const [];
    final out = <String>[];
    for (final raw in provider()) {
      final trimmed = raw.trim();
      if (trimmed.length >= 4) {
        out.add(trimmed);
      }
    }
    out.sort((a, b) => b.length.compareTo(a.length));
    return out;
  }

  static String scrubText(String text, {Iterable<String> extraSecrets = const []}) {
    if (text.isEmpty) return text;
    var out = text;

    final combined = <String>{
      ...currentSecrets(),
      for (final s in extraSecrets)
        if (s.trim().length >= 4) s.trim(),
    }.toList()
      ..sort((a, b) => b.length.compareTo(a.length));

    for (final secret in combined) {
      out = out.replaceAll(secret, '[REDACTED]');
    }
    return out;
  }

  static Map<String, dynamic> redactArguments(Map<String, dynamic> args) {
    final out = <String, dynamic>{};
    for (final entry in args.entries) {
      final key = entry.key;
      final val = entry.value;
      if (_sensitiveArgKeyPattern.hasMatch(key)) {
        out[key] = '[REDACTED]';
      } else if (val is Map) {
        out[key] = redactArguments(Map<String, dynamic>.from(val));
      } else if (val is List) {
        out[key] = val.map((item) {
          if (item is Map) {
            return redactArguments(Map<String, dynamic>.from(item));
          }
          if (item is String) return scrubText(item);
          return item;
        }).toList();
      } else if (val is String) {
        out[key] = scrubText(val);
      } else {
        out[key] = val;
      }
    }
    return out;
  }
}
