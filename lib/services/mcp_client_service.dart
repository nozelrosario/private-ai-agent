import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/agent_tool.dart';
import '../models/mcp_server.dart';
import 'mcp_auth_provider.dart';

class McpSseEvent {
  final String event;
  final String data;
  final String? id;

  const McpSseEvent({
    this.event = 'message',
    required this.data,
    this.id,
  });
}

/// Parses an HTTP UTF-8 byte stream into Server-Sent Events frames (`event:`,
/// multi-line `data:`, `id:`, blank-line flush, ignoring `:comment` lines).
/// Shared between [McpClientService] and [AiService.sendMessageStream].
Stream<McpSseEvent> parseSseByteStream(Stream<List<int>> byteStream) async* {
  String currentEvent = 'message';
  String? currentId;
  final dataLines = <String>[];

  McpSseEvent? flushFrame() {
    if (dataLines.isEmpty) {
      currentEvent = 'message';
      return null;
    }
    final frame = McpSseEvent(
      event: currentEvent,
      data: dataLines.join('\n'),
      id: currentId,
    );
    currentEvent = 'message';
    dataLines.clear();
    return frame;
  }

  final lines = byteStream
      .transform(utf8.decoder)
      .transform(const LineSplitter());

  await for (final rawLine in lines) {
    final line = rawLine.endsWith('\r')
        ? rawLine.substring(0, rawLine.length - 1)
        : rawLine;
    if (line.isEmpty) {
      final frame = flushFrame();
      if (frame != null) yield frame;
      continue;
    }
    if (line.startsWith(':')) {
      continue;
    }
    final colonIdx = line.indexOf(':');
    final String field;
    String value;
    if (colonIdx < 0) {
      field = line;
      value = '';
    } else {
      field = line.substring(0, colonIdx);
      value = line.substring(colonIdx + 1);
      if (value.startsWith(' ')) {
        value = value.substring(1);
      }
    }

    switch (field) {
      case 'event':
        currentEvent = value.isEmpty ? 'message' : value;
      case 'data':
        dataLines.add(value);
      case 'id':
        if (!value.contains('\u0000')) {
          currentId = value;
        }
      default:
        break;
    }
  }

  final trailing = flushFrame();
  if (trailing != null) yield trailing;
}

class McpCapabilitiesDiscovery {
  final McpTransportMode detectedTransport;
  final String protocolVersion;
  final List<McpToolDescriptor> tools;
  final List<McpResourceDescriptor> resources;
  final List<McpResourceTemplateDescriptor> resourceTemplates;
  final List<McpPromptDescriptor> prompts;

  const McpCapabilitiesDiscovery({
    required this.detectedTransport,
    required this.protocolVersion,
    this.tools = const [],
    this.resources = const [],
    this.resourceTemplates = const [],
    this.prompts = const [],
  });
}

class _McpActiveSession {
  final McpServerConfig server;
  final Uri baseUri;
  final HttpClient httpClient;
  final McpTransportMode mode;
  String protocolVersion;
  String? streamableSessionId;
  Uri? legacyPostEndpoint;
  StreamSubscription<McpSseEvent>? legacySseSub;
  final Map<int, Completer<Map<String, dynamic>>> pendingSseRequests = {};
  bool closed = false;

  _McpActiveSession({
    required this.server,
    required this.baseUri,
    required this.httpClient,
    required this.mode,
    required this.protocolVersion,
    this.streamableSessionId,
    this.legacyPostEndpoint,
  });
}

/// Pure-Dart JSON-RPC 2.0 MCP client supporting Streamable HTTP and Legacy
/// HTTP+SSE transports across foreground UI and headless `MacroForegroundService`.
class McpClientService {
  static const String latestProtocolVersion = '2025-11-25';
  static const Duration defaultConnectTimeout = Duration(seconds: 10);
  static const Duration defaultCallTimeout = Duration(seconds: 30);
  static const int maxPaginationPages = 10;
  static const int inlineTextLimitChars = 12000;
  static const int maxAttachmentBytes = 5 * 1024 * 1024;

  final McpAuthProvider _authProvider;
  final HttpClient Function(McpServerConfig server)? _httpClientFactory;
  final Future<Directory> Function()? _workspaceDirectoryProvider;

  int _nextRpcId = 1;

  McpClientService({
    required McpAuthProvider authProvider,
    HttpClient Function(McpServerConfig server)? httpClientFactory,
    Future<Directory> Function()? workspaceDirectoryProvider,
  })  : _authProvider = authProvider,
        _httpClientFactory = httpClientFactory,
        _workspaceDirectoryProvider = workspaceDirectoryProvider;

  int _allocateRpcId() => _nextRpcId++;

  @visibleForTesting
  static bool shouldTrustSelfSignedCertForTest(
    McpServerConfig server,
    Uri targetUri,
    String host,
    int port,
  ) {
    if (!server.trustSelfSignedCert ||
        targetUri.scheme.toLowerCase() != 'https') {
      return false;
    }
    final expectedHost = targetUri.host.toLowerCase();
    final expectedPort = McpServerConfig.normalizedPort(targetUri);
    return host.toLowerCase() == expectedHost && port == expectedPort;
  }

  HttpClient _createHttpClient(McpServerConfig server, Uri targetUri) {
    final client = _httpClientFactory != null
        ? _httpClientFactory!(server)
        : HttpClient();
    client.connectionTimeout = defaultConnectTimeout;

    // Only relax certificate verification for this exact host/port when
    // trustSelfSignedCert is explicitly opted in on this server.
    if (server.trustSelfSignedCert &&
        targetUri.scheme.toLowerCase() == 'https') {
      client.badCertificateCallback =
          (X509Certificate cert, String host, int port) =>
              shouldTrustSelfSignedCertForTest(server, targetUri, host, port);
    }
    return client;
  }

  Uri _validateServerUri(McpServerConfig server) {
    final validation = McpServerConfig.validateUrl(server.url);
    if (!validation.isValid || validation.uri == null) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.protocolError,
        message: validation.error ?? 'Invalid MCP server URL.',
      );
    }
    return validation.uri!;
  }

  static bool _isSameOrigin(Uri baseUri, Uri candidateUri) {
    return baseUri.scheme.toLowerCase() == candidateUri.scheme.toLowerCase() &&
        baseUri.host.toLowerCase() == candidateUri.host.toLowerCase() &&
        McpServerConfig.normalizedPort(baseUri) ==
            McpServerConfig.normalizedPort(candidateUri);
  }

  static Never _throwMappedTransportError(
    McpServerConfig server,
    Object error, {
    McpCancelToken? cancelToken,
  }) {
    if (cancelToken != null && cancelToken.isCancelled) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.cancelled,
        message: cancelToken.reason ?? 'MCP operation cancelled.',
      );
    }
    if (error is McpClientException) throw error;
    final cleanMsg = McpSecretRedactor.scrubText(error.toString());
    if (error is TimeoutException) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.timeout,
        message: 'Timed out communicating with ${server.slug}: $cleanMsg',
      );
    }
    if (error is HandshakeException || error is TlsException) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.tlsUntrusted,
        message:
            'TLS certificate verification failed for ${server.slug}. Enable "Trust Self-Signed Certificate" only for trusted local endpoints. ($cleanMsg)',
      );
    }
    if (error is SocketException) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.unreachable,
        message: 'MCP server ${server.slug} is unreachable: $cleanMsg',
      );
    }
    throw McpClientException(
      serverSlug: server.slug,
      kind: McpErrorKind.unreachable,
      message: 'MCP error on ${server.slug}: $cleanMsg',
    );
  }

  static void _checkHttpStatus(
    McpServerConfig server,
    HttpClientResponse response,
    String responseBody,
  ) {
    final code = response.statusCode;
    if (code >= 300 && code < 400) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.forbidden,
        httpStatus: code,
        message:
            'HTTP redirect ($code) rejected to prevent cross-origin credential leakage.',
      );
    }
    if (code == 401 || code == 403) {
      final wwwAuthHeader = response.headers.value(HttpHeaders.wwwAuthenticateHeader);
      final parsedChallenge = McpWwwAuthenticateInfo.parse(wwwAuthHeader);
      final isOAuth = parsedChallenge?.indicatesOAuth == true;
      final hint = isOAuth
          ? ' Server advertises OAuth 2.1 (${parsedChallenge!.scheme}); interactive OAuth 2.1 PKCE is not yet supported in V1—configure a static Bearer token or PAT if supported.'
          : '';
      throw McpClientException(
        serverSlug: server.slug,
        kind: code == 401 ? McpErrorKind.authRequired : McpErrorKind.forbidden,
        httpStatus: code,
        message: McpSecretRedactor.scrubText(
          'Authentication failed ($code) on ${server.slug}.$hint'
          '${responseBody.trim().isNotEmpty ? " ${responseBody.trim()}" : ""}',
        ),
      );
    }
  }

  Future<_McpActiveSession> _openSession(
    McpServerConfig server, {
    McpCancelToken? cancelToken,
  }) async {
    final baseUri = _validateServerUri(server);
    if (cancelToken?.isCancelled == true) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.cancelled,
        message: cancelToken?.reason ?? 'Cancelled before connect.',
      );
    }

    final client = _createHttpClient(server, baseUri);
    void onCancel() {
      try {
        client.close(force: true);
      } catch (_) {}
    }

    cancelToken?.addListener(onCancel);

    try {
      if (server.transport == McpTransportMode.sse) {
        return await _openLegacySseSession(
          server,
          baseUri,
          client,
          cancelToken: cancelToken,
        );
      }

      try {
        return await _openStreamableSession(
          server,
          baseUri,
          client,
          cancelToken: cancelToken,
        );
      } on McpClientException catch (e) {
        final canFallback = server.transport == McpTransportMode.auto &&
            e.kind == McpErrorKind.protocolError &&
            (e.httpStatus == 404 ||
                e.httpStatus == 405 ||
                e.httpStatus == 400 ||
                e.httpStatus == 406 ||
                e.httpStatus == 415);
        if (!canFallback) rethrow;
        return await _openLegacySseSession(
          server,
          baseUri,
          client,
          cancelToken: cancelToken,
        );
      }
    } catch (e) {
      try {
        client.close(force: true);
      } catch (_) {}
      cancelToken?.removeListener(onCancel);
      _throwMappedTransportError(server, e, cancelToken: cancelToken);
    }
  }

  Future<_McpActiveSession> _openStreamableSession(
    McpServerConfig server,
    Uri baseUri,
    HttpClient client, {
    McpCancelToken? cancelToken,
  }) async {
    final initId = _allocateRpcId();
    final initReqBody = {
      'jsonrpc': '2.0',
      'id': initId,
      'method': 'initialize',
      'params': {
        'protocolVersion': latestProtocolVersion,
        'capabilities': <String, dynamic>{},
        'clientInfo': {
          'name': 'PrivateAgent',
          'version': '1.2.0',
        },
      },
    };

    final res = await _postJsonRpcRaw(
      server: server,
      client: client,
      targetUri: baseUri,
      payload: initReqBody,
      protocolVersion: latestProtocolVersion,
      timeout: defaultConnectTimeout,
      cancelToken: cancelToken,
    );

    final session = _McpActiveSession(
      server: server,
      baseUri: baseUri,
      httpClient: client,
      mode: McpTransportMode.streamableHttp,
      protocolVersion: _extractNegotiatedProtocolVersion(res.rpcBody),
      streamableSessionId: res.sessionId,
    );

    // Send notifications/initialized (best effort per MCP spec).
    await _postJsonRpcNotification(
      server: server,
      client: client,
      targetUri: baseUri,
      method: 'notifications/initialized',
      protocolVersion: session.protocolVersion,
      sessionId: session.streamableSessionId,
      cancelToken: cancelToken,
    );

    return session;
  }

  Future<_McpActiveSession> _openLegacySseSession(
    McpServerConfig server,
    Uri baseUri,
    HttpClient client, {
    McpCancelToken? cancelToken,
  }) async {
    final req = await client.getUrl(baseUri).timeout(defaultConnectTimeout);
    req.followRedirects = false;
    req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    final authHeaders = await _authProvider.resolveHeaders(server, baseUri);
    for (final entry in authHeaders.entries) {
      req.headers.set(entry.key, entry.value);
    }

    final response = await req.close().timeout(defaultConnectTimeout);
    if (response.statusCode >= 300) {
      final errBody = await response.transform(utf8.decoder).join();
      _checkHttpStatus(server, response, errBody);
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.protocolError,
        httpStatus: response.statusCode,
        message: 'Legacy SSE handshake failed with HTTP ${response.statusCode}.',
      );
    }

    final endpointCompleter = Completer<Uri>();
    final session = _McpActiveSession(
      server: server,
      baseUri: baseUri,
      httpClient: client,
      mode: McpTransportMode.sse,
      protocolVersion: latestProtocolVersion,
    );

    void cancelPending(Object err) {
      if (!endpointCompleter.isCompleted) {
        endpointCompleter.completeError(err);
      }
      for (final c in session.pendingSseRequests.values) {
        if (!c.isCompleted) c.completeError(err);
      }
      session.pendingSseRequests.clear();
    }

    session.legacySseSub = parseSseByteStream(response).listen(
      (event) {
        if (event.event == 'endpoint') {
          try {
            final resolved = baseUri.resolve(event.data.trim());
            if (!_isSameOrigin(baseUri, resolved)) {
              cancelPending(
                McpClientException(
                  serverSlug: server.slug,
                  kind: McpErrorKind.forbidden,
                  message:
                      'Rejected cross-origin SSE endpoint "${resolved.toString()}" to prevent credential leak.',
                ),
              );
              return;
            }
            session.legacyPostEndpoint = resolved;
            if (!endpointCompleter.isCompleted) {
              endpointCompleter.complete(resolved);
            }
          } catch (e) {
            cancelPending(
              McpClientException(
                serverSlug: server.slug,
                kind: McpErrorKind.protocolError,
                message: 'Invalid SSE endpoint URI: $e',
              ),
            );
          }
          return;
        }

        if (event.data.trim().isEmpty) return;
        try {
          final decoded = jsonDecode(event.data);
          _dispatchIncomingSseJson(session, decoded);
        } catch (_) {}
      },
      onError: (Object err) {
        cancelPending(err);
      },
      onDone: () {
        if (!session.closed) {
          cancelPending(
            McpClientException(
              serverSlug: server.slug,
              kind: McpErrorKind.unreachable,
              message: 'Legacy SSE stream closed unexpectedly.',
            ),
          );
        }
      },
      cancelOnError: false,
    );

    void onTokenCancel() {
      cancelPending(
        McpClientException(
          serverSlug: server.slug,
          kind: McpErrorKind.cancelled,
          message: cancelToken?.reason ?? 'Cancelled',
        ),
      );
    }

    cancelToken?.addListener(onTokenCancel);

    final postEndpoint = await endpointCompleter.future.timeout(
      defaultConnectTimeout,
      onTimeout: () => throw TimeoutException('SSE endpoint event timed out'),
    );

    // Send initialize over SSE POST + wait for matching response on SSE stream.
    final initResp = await _sendRpcViaSession(
      session,
      method: 'initialize',
      params: {
        'protocolVersion': latestProtocolVersion,
        'capabilities': <String, dynamic>{},
        'clientInfo': {
          'name': 'PrivateAgent',
          'version': '1.2.0',
        },
      },
      timeout: defaultConnectTimeout,
      cancelToken: cancelToken,
    );
    session.protocolVersion = _extractNegotiatedProtocolVersion(initResp);

    await _postJsonRpcNotification(
      server: server,
      client: client,
      targetUri: postEndpoint,
      method: 'notifications/initialized',
      protocolVersion: session.protocolVersion,
      cancelToken: cancelToken,
    );

    return session;
  }

  void _dispatchIncomingSseJson(_McpActiveSession session, dynamic decoded) {
    if (decoded is List) {
      for (final item in decoded) {
        _dispatchIncomingSseJson(session, item);
      }
      return;
    }
    if (decoded is! Map) return;
    final msg = Map<String, dynamic>.from(decoded);
    final rawId = msg['id'];
    final method = msg['method']?.toString();

    // Unsolicited server-initiated RPC request (`id != null && method != null`):
    // reply with JSON-RPC -32601 so compliant servers don't hang waiting.
    if (rawId != null && method != null && method.isNotEmpty) {
      final target = session.legacyPostEndpoint ?? session.baseUri;
      unawaited(
        _sendRawJsonBody(
          server: session.server,
          client: session.httpClient,
          targetUri: target,
          payload: {
            'jsonrpc': '2.0',
            'id': rawId,
            'error': {
              'code': -32601,
              'message': 'Method "$method" is not supported by client.',
            },
          },
          protocolVersion: session.protocolVersion,
          sessionId: session.streamableSessionId,
        ).catchError((_) {}),
      );
      return;
    }

    if (rawId is int) {
      final completer = session.pendingSseRequests.remove(rawId);
      if (completer != null && !completer.isCompleted) {
        completer.complete(msg);
      }
    }
  }

  static String _extractNegotiatedProtocolVersion(Map<String, dynamic> rpc) {
    final res = rpc['result'];
    if (res is Map) {
      final v = res['protocolVersion']?.toString().trim() ?? '';
      if (v.isNotEmpty) return v;
    }
    return latestProtocolVersion;
  }

  Future<Map<String, dynamic>> _sendRpcViaSession(
    _McpActiveSession session, {
    required String method,
    Map<String, dynamic>? params,
    Duration timeout = defaultCallTimeout,
    McpCancelToken? cancelToken,
    bool allowSessionRetry = true,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw McpClientException(
        serverSlug: session.server.slug,
        kind: McpErrorKind.cancelled,
        message: cancelToken?.reason ?? 'Operation cancelled.',
      );
    }

    final rpcId = _allocateRpcId();
    final payload = <String, dynamic>{
      'jsonrpc': '2.0',
      'id': rpcId,
      'method': method,
      if (params != null) 'params': params,
    };

    if (session.mode == McpTransportMode.sse) {
      final postUri = session.legacyPostEndpoint ?? session.baseUri;
      final completer = Completer<Map<String, dynamic>>();
      session.pendingSseRequests[rpcId] = completer;

      try {
        await _postJsonRpcNotificationRaw(
          server: session.server,
          client: session.httpClient,
          targetUri: postUri,
          payload: payload,
          protocolVersion: session.protocolVersion,
          cancelToken: cancelToken,
        );
        final msg = await completer.future.timeout(timeout);
        return _unwrapRpcOrThrow(session.server, msg);
      } catch (e) {
        session.pendingSseRequests.remove(rpcId);
        rethrow;
      }
    }

    // Streamable HTTP path
    try {
      final raw = await _postJsonRpcRaw(
        server: session.server,
        client: session.httpClient,
        targetUri: session.baseUri,
        payload: payload,
        protocolVersion: session.protocolVersion,
        sessionId: session.streamableSessionId,
        timeout: timeout,
        cancelToken: cancelToken,
      );
      if (raw.sessionId != null && raw.sessionId!.isNotEmpty) {
        session.streamableSessionId = raw.sessionId;
      }
      return _unwrapRpcOrThrow(session.server, raw.rpcBody);
    } on McpClientException catch (e) {
      if (allowSessionRetry &&
          e.httpStatus == 404 &&
          session.streamableSessionId != null) {
        // Session expired: re-initialize once and retry.
        session.streamableSessionId = null;
        final reinit = await _postJsonRpcRaw(
          server: session.server,
          client: session.httpClient,
          targetUri: session.baseUri,
          payload: {
            'jsonrpc': '2.0',
            'id': _allocateRpcId(),
            'method': 'initialize',
            'params': {
              'protocolVersion': latestProtocolVersion,
              'capabilities': <String, dynamic>{},
              'clientInfo': {'name': 'PrivateAgent', 'version': '1.2.0'},
            },
          },
          protocolVersion: latestProtocolVersion,
          timeout: defaultConnectTimeout,
          cancelToken: cancelToken,
        );
        session.streamableSessionId = reinit.sessionId;
        await _postJsonRpcNotification(
          server: session.server,
          client: session.httpClient,
          targetUri: session.baseUri,
          method: 'notifications/initialized',
          protocolVersion: session.protocolVersion,
          sessionId: session.streamableSessionId,
          cancelToken: cancelToken,
        );
        return _sendRpcViaSession(
          session,
          method: method,
          params: params,
          timeout: timeout,
          cancelToken: cancelToken,
          allowSessionRetry: false,
        );
      }
      rethrow;
    }
  }

  static Map<String, dynamic> _unwrapRpcOrThrow(
    McpServerConfig server,
    Map<String, dynamic> rpc,
  ) {
    final err = rpc['error'];
    if (err is Map) {
      final code = err['code'] is int ? err['code'] as int : null;
      final msg = McpSecretRedactor.scrubText(
        err['message']?.toString() ?? 'JSON-RPC error',
      );
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.protocolError,
        jsonRpcCode: code,
        message: msg,
      );
    }
    return rpc;
  }

  Future<({Map<String, dynamic> rpcBody, String? sessionId})> _postJsonRpcRaw({
    required McpServerConfig server,
    required HttpClient client,
    required Uri targetUri,
    required Map<String, dynamic> payload,
    required String protocolVersion,
    String? sessionId,
    Duration timeout = defaultCallTimeout,
    McpCancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.cancelled,
        message: cancelToken?.reason ?? 'Cancelled',
      );
    }
    final req = await client.postUrl(targetUri).timeout(timeout);
    req.followRedirects = false;
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    req.headers.set(
      HttpHeaders.acceptHeader,
      'application/json, text/event-stream',
    );
    req.headers.set('MCP-Protocol-Version', protocolVersion);
    if (sessionId != null && sessionId.isNotEmpty) {
      req.headers.set('Mcp-Session-Id', sessionId);
    }

    final authHeaders = await _authProvider.resolveHeaders(server, targetUri);
    for (final entry in authHeaders.entries) {
      req.headers.set(entry.key, entry.value);
    }

    req.add(utf8.encode(jsonEncode(payload)));
    final response = await req.close().timeout(timeout);
    final respSessionId = response.headers.value('mcp-session-id');

    if (response.statusCode == 202) {
      await response.drain<void>();
      return (rpcBody: <String, dynamic>{'result': <String, dynamic>{}}, sessionId: respSessionId);
    }

    final contentType =
        (response.headers.contentType?.mimeType ?? '').toLowerCase();

    if (response.statusCode >= 300) {
      final errBody = await response.transform(utf8.decoder).join();
      _checkHttpStatus(server, response, errBody);
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.protocolError,
        httpStatus: response.statusCode,
        message: McpSecretRedactor.scrubText(
          'HTTP ${response.statusCode} from ${server.slug}: ${errBody.trim()}',
        ),
      );
    }

    if (contentType == 'text/event-stream') {
      final targetId = payload['id'];
      await for (final evt in parseSseByteStream(response).timeout(timeout)) {
        if (evt.data.trim().isEmpty) continue;
        try {
          final decoded = jsonDecode(evt.data);
          final found = _findRpcById(decoded, targetId);
          if (found != null) {
            return (rpcBody: found, sessionId: respSessionId);
          }
          // Unsolicited server-initiated RPC inside Streamable SSE response
          if (decoded is Map &&
              decoded['id'] != null &&
              decoded['method'] != null) {
            final methodName = decoded['method'].toString();
            unawaited(
              _sendRawJsonBody(
                server: server,
                client: client,
                targetUri: targetUri,
                payload: {
                  'jsonrpc': '2.0',
                  'id': decoded['id'],
                  'error': {
                    'code': -32601,
                    'message': 'Method "$methodName" is not supported by client.',
                  },
                },
                protocolVersion: protocolVersion,
                sessionId: respSessionId ?? sessionId,
              ).catchError((_) {}),
            );
          }
        } catch (_) {}
      }
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.protocolError,
        message: 'SSE stream ended without JSON-RPC response for id=$targetId.',
      );
    }

    final rawText = await response.transform(utf8.decoder).join().timeout(timeout);
    dynamic decoded;
    try {
      decoded = jsonDecode(rawText);
    } catch (_) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.protocolError,
        httpStatus: response.statusCode,
        message: McpSecretRedactor.scrubText(
          'Expected JSON-RPC response from ${server.slug}, received non-JSON body.',
        ),
      );
    }

    final matched = _findRpcById(decoded, payload['id']);
    if (matched != null) {
      return (rpcBody: matched, sessionId: respSessionId);
    }
    if (decoded is Map) {
      return (
        rpcBody: Map<String, dynamic>.from(decoded),
        sessionId: respSessionId,
      );
    }
    throw McpClientException(
      serverSlug: server.slug,
      kind: McpErrorKind.protocolError,
      message: 'Malformed JSON-RPC payload from ${server.slug}.',
    );
  }

  static Map<String, dynamic>? _findRpcById(dynamic decoded, dynamic targetId) {
    if (decoded is List) {
      for (final item in decoded) {
        final found = _findRpcById(item, targetId);
        if (found != null) return found;
      }
      return null;
    }
    if (decoded is Map) {
      if (targetId == null || decoded['id'] == targetId) {
        return Map<String, dynamic>.from(decoded);
      }
    }
    return null;
  }

  Future<void> _postJsonRpcNotification({
    required McpServerConfig server,
    required HttpClient client,
    required Uri targetUri,
    required String method,
    required String protocolVersion,
    String? sessionId,
    McpCancelToken? cancelToken,
  }) async {
    try {
      await _postJsonRpcNotificationRaw(
        server: server,
        client: client,
        targetUri: targetUri,
        payload: {'jsonrpc': '2.0', 'method': method},
        protocolVersion: protocolVersion,
        sessionId: sessionId,
        cancelToken: cancelToken,
      );
    } catch (_) {}
  }

  Future<void> _postJsonRpcNotificationRaw({
    required McpServerConfig server,
    required HttpClient client,
    required Uri targetUri,
    required Map<String, dynamic> payload,
    required String protocolVersion,
    String? sessionId,
    McpCancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.cancelled,
        message: cancelToken?.reason ?? 'Cancelled',
      );
    }
    final req = await client.postUrl(targetUri).timeout(defaultConnectTimeout);
    req.followRedirects = false;
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    req.headers.set(
      HttpHeaders.acceptHeader,
      'application/json, text/event-stream',
    );
    req.headers.set('MCP-Protocol-Version', protocolVersion);
    if (sessionId != null && sessionId.isNotEmpty) {
      req.headers.set('Mcp-Session-Id', sessionId);
    }
    final authHeaders = await _authProvider.resolveHeaders(server, targetUri);
    for (final entry in authHeaders.entries) {
      req.headers.set(entry.key, entry.value);
    }
    req.add(utf8.encode(jsonEncode(payload)));
    final resp = await req.close().timeout(defaultConnectTimeout);
    final body = resp.statusCode >= 300
        ? await resp.transform(utf8.decoder).join()
        : '';
    if (resp.statusCode >= 300) {
      _checkHttpStatus(server, resp, body);
      throw McpClientException(
        serverSlug: server.slug,
        kind: McpErrorKind.protocolError,
        httpStatus: resp.statusCode,
        message: McpSecretRedactor.scrubText(
          'HTTP ${resp.statusCode} dispatching RPC to ${server.slug}. $body',
        ),
      );
    }
    await resp.drain<void>();
  }

  Future<void> _sendRawJsonBody({
    required McpServerConfig server,
    required HttpClient client,
    required Uri targetUri,
    required Map<String, dynamic> payload,
    required String protocolVersion,
    String? sessionId,
  }) async {
    final req = await client.postUrl(targetUri).timeout(const Duration(seconds: 5));
    req.followRedirects = false;
    req.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    req.headers.set('MCP-Protocol-Version', protocolVersion);
    if (sessionId != null && sessionId.isNotEmpty) {
      req.headers.set('Mcp-Session-Id', sessionId);
    }
    final authHeaders = await _authProvider.resolveHeaders(server, targetUri);
    for (final entry in authHeaders.entries) {
      req.headers.set(entry.key, entry.value);
    }
    req.add(utf8.encode(jsonEncode(payload)));
    final resp = await req.close().timeout(const Duration(seconds: 5));
    await resp.drain<void>();
  }

  Future<void> _closeSession(_McpActiveSession session) async {
    session.closed = true;
    try {
      await session.legacySseSub?.cancel();
    } catch (_) {}
    if (session.mode == McpTransportMode.streamableHttp &&
        session.streamableSessionId != null &&
        session.streamableSessionId!.isNotEmpty) {
      try {
        final req = await session.httpClient
            .deleteUrl(session.baseUri)
            .timeout(const Duration(seconds: 3));
        req.followRedirects = false;
        req.headers.set('MCP-Protocol-Version', session.protocolVersion);
        req.headers.set('Mcp-Session-Id', session.streamableSessionId!);
        final authHeaders = await _authProvider.resolveHeaders(
          session.server,
          session.baseUri,
        );
        for (final entry in authHeaders.entries) {
          req.headers.set(entry.key, entry.value);
        }
        final resp = await req.close().timeout(const Duration(seconds: 3));
        await resp.drain<void>();
      } catch (_) {}
    }
    try {
      session.httpClient.close(force: true);
    } catch (_) {}
  }

  Future<T> _withSession<T>(
    McpServerConfig server,
    Future<T> Function(_McpActiveSession session) action, {
    McpCancelToken? cancelToken,
  }) async {
    final session = await _openSession(server, cancelToken: cancelToken);
    try {
      return await action(session);
    } catch (e) {
      _throwMappedTransportError(server, e, cancelToken: cancelToken);
    } finally {
      await _closeSession(session);
    }
  }

  Future<List<Map<String, dynamic>>> _collectPaginated(
    _McpActiveSession session, {
    required String method,
    required String listKey,
    McpCancelToken? cancelToken,
  }) async {
    final items = <Map<String, dynamic>>[];
    String? cursor;

    for (var page = 0; page < maxPaginationPages; page++) {
      final rpc = await _sendRpcViaSession(
        session,
        method: method,
        params: cursor != null ? {'cursor': cursor} : null,
        timeout: defaultConnectTimeout,
        cancelToken: cancelToken,
      );
      final res = rpc['result'];
      if (res is Map) {
        final rawList = res[listKey];
        if (rawList is List) {
          for (final item in rawList) {
            if (item is Map) {
              items.add(Map<String, dynamic>.from(item));
            }
          }
        }
        final next = res['nextCursor']?.toString().trim() ?? '';
        if (next.isEmpty) break;
        cursor = next;
      } else {
        break;
      }
    }
    return items;
  }

  Future<McpCapabilitiesDiscovery> refreshCapabilities(
    McpServerConfig server, {
    McpCancelToken? cancelToken,
  }) async {
    return _withSession(
      server,
      (session) async {
        final rawTools = await _collectPaginated(
          session,
          method: 'tools/list',
          listKey: 'tools',
          cancelToken: cancelToken,
        );

        Future<List<Map<String, dynamic>>> safeOptionalList(
          String method,
          String key,
        ) async {
          try {
            return await _collectPaginated(
              session,
              method: method,
              listKey: key,
              cancelToken: cancelToken,
            );
          } on McpClientException catch (e) {
            if (e.jsonRpcCode == -32601 || e.jsonRpcCode == -32600) {
              return const [];
            }
            rethrow;
          }
        }

        final rawResources = await safeOptionalList('resources/list', 'resources');
        final rawTemplates = await safeOptionalList(
          'resources/templates/list',
          'resourceTemplates',
        );
        final rawPrompts = await safeOptionalList('prompts/list', 'prompts');

        return McpCapabilitiesDiscovery(
          detectedTransport: session.mode,
          protocolVersion: session.protocolVersion,
          tools: rawTools
              .map(McpToolDescriptor.fromJson)
              .where((t) => t.name.isNotEmpty)
              .toList(),
          resources: rawResources
              .map(McpResourceDescriptor.fromJson)
              .where((r) => r.uri.isNotEmpty)
              .toList(),
          resourceTemplates: rawTemplates
              .map(McpResourceTemplateDescriptor.fromJson)
              .where((t) => t.uriTemplate.isNotEmpty)
              .toList(),
          prompts: rawPrompts
              .map(McpPromptDescriptor.fromJson)
              .where((p) => p.name.isNotEmpty)
              .toList(),
        );
      },
      cancelToken: cancelToken,
    );
  }

  Future<AgentToolResult> callTool(
    McpServerConfig server, {
    required String rawToolName,
    Map<String, dynamic> arguments = const {},
    McpCancelToken? cancelToken,
  }) async {
    return _withSession(
      server,
      (session) async {
        final rpc = await _sendRpcViaSession(
          session,
          method: 'tools/call',
          params: {
            'name': rawToolName,
            'arguments': arguments,
          },
          timeout: defaultCallTimeout,
          cancelToken: cancelToken,
        );
        final res = rpc['result'];
        final resMap = res is Map
            ? Map<String, dynamic>.from(res)
            : <String, dynamic>{};
        final isError = resMap['isError'] == true;
        return await _formatToolOrResourceResult(
          server: server,
          sourceTool: 'mcp__${server.slug}__$rawToolName',
          rawPayload: resMap,
          isError: isError,
        );
      },
      cancelToken: cancelToken,
    );
  }

  Future<Map<String, dynamic>> listResources(
    McpServerConfig server, {
    String? cursor,
    McpCancelToken? cancelToken,
  }) async {
    return _withSession(
      server,
      (session) async {
        final resRpc = await _sendRpcViaSession(
          session,
          method: 'resources/list',
          params: cursor != null && cursor.isNotEmpty ? {'cursor': cursor} : null,
          timeout: defaultConnectTimeout,
          cancelToken: cancelToken,
        );
        final resMap = resRpc['result'] is Map
            ? Map<String, dynamic>.from(resRpc['result'] as Map)
            : <String, dynamic>{};
        var templates = <dynamic>[];
        try {
          final tplRpc = await _sendRpcViaSession(
            session,
            method: 'resources/templates/list',
            timeout: defaultConnectTimeout,
            cancelToken: cancelToken,
          );
          if (tplRpc['result'] is Map) {
            templates =
                (tplRpc['result']['resourceTemplates'] as List?) ?? const [];
          }
        } catch (_) {}
        return {
          'resources': resMap['resources'] ?? const [],
          'resource_templates': templates,
          if (resMap['nextCursor'] != null) 'nextCursor': resMap['nextCursor'],
        };
      },
      cancelToken: cancelToken,
    );
  }

  Future<AgentToolResult> readResource(
    McpServerConfig server, {
    required String uri,
    McpCancelToken? cancelToken,
  }) async {
    return _withSession(
      server,
      (session) async {
        final rpc = await _sendRpcViaSession(
          session,
          method: 'resources/read',
          params: {'uri': uri},
          timeout: defaultCallTimeout,
          cancelToken: cancelToken,
        );
        final resMap = rpc['result'] is Map
            ? Map<String, dynamic>.from(rpc['result'] as Map)
            : <String, dynamic>{};
        return await _formatToolOrResourceResult(
          server: server,
          sourceTool: 'mcp_read_resource',
          rawPayload: resMap,
          isError: false,
        );
      },
      cancelToken: cancelToken,
    );
  }

  Future<Map<String, dynamic>> listPrompts(
    McpServerConfig server, {
    String? cursor,
    McpCancelToken? cancelToken,
  }) async {
    return _withSession(
      server,
      (session) async {
        final rpc = await _sendRpcViaSession(
          session,
          method: 'prompts/list',
          params: cursor != null && cursor.isNotEmpty ? {'cursor': cursor} : null,
          timeout: defaultConnectTimeout,
          cancelToken: cancelToken,
        );
        return rpc['result'] is Map
            ? Map<String, dynamic>.from(rpc['result'] as Map)
            : <String, dynamic>{};
      },
      cancelToken: cancelToken,
    );
  }

  Future<Map<String, dynamic>> getPrompt(
    McpServerConfig server, {
    required String name,
    Map<String, String> arguments = const {},
    McpCancelToken? cancelToken,
  }) async {
    return _withSession(
      server,
      (session) async {
        final rpc = await _sendRpcViaSession(
          session,
          method: 'prompts/get',
          params: {
            'name': name,
            if (arguments.isNotEmpty) 'arguments': arguments,
          },
          timeout: defaultCallTimeout,
          cancelToken: cancelToken,
        );
        return rpc['result'] is Map
            ? Map<String, dynamic>.from(rpc['result'] as Map)
            : <String, dynamic>{};
      },
      cancelToken: cancelToken,
    );
  }

  Future<Directory> _resolveWorkspaceRoot() async {
    if (_workspaceDirectoryProvider != null) {
      return await _workspaceDirectoryProvider!();
    }
    return await getApplicationDocumentsDirectory();
  }

  Future<String?> _persistBinaryAttachment(
    String base64Data, {
    required String mimeType,
    required int index,
  }) async {
    try {
      final bytes = base64Decode(base64Data.trim());
      if (bytes.isEmpty || bytes.length > maxAttachmentBytes) {
        return null;
      }
      final root = await _resolveWorkspaceRoot();
      final capDir = Directory('${root.path}/agent_workspace/captures');
      if (!await capDir.exists()) {
        await capDir.create(recursive: true);
      }
      final ext = _extensionForMime(mimeType);
      final file = File(
        '${capDir.path}/mcp_${DateTime.now().millisecondsSinceEpoch}_$index.$ext',
      );
      await file.writeAsBytes(bytes, flush: true);
      return file.path;
    } catch (_) {
      return null;
    }
  }

  Future<String?> _spillLargeTextToWorkspace(String content) async {
    try {
      final root = await _resolveWorkspaceRoot();
      final tmpDir = Directory('${root.path}/agent_workspace/tmp');
      if (!await tmpDir.exists()) {
        await tmpDir.create(recursive: true);
      }
      final fileName =
          'mcp_output_${DateTime.now().millisecondsSinceEpoch}.txt';
      final file = File('${tmpDir.path}/$fileName');
      await file.writeAsString(content, flush: true);
      return 'agent_workspace/tmp/$fileName';
    } catch (_) {
      return null;
    }
  }

  static String _extensionForMime(String mimeType) {
    final lower = mimeType.toLowerCase();
    if (lower.contains('png')) return 'png';
    if (lower.contains('jpeg') || lower.contains('jpg')) return 'jpg';
    if (lower.contains('webp')) return 'webp';
    if (lower.contains('gif')) return 'gif';
    if (lower.contains('mp3') || lower.contains('mpeg')) return 'mp3';
    if (lower.contains('wav')) return 'wav';
    if (lower.contains('ogg')) return 'ogg';
    if (lower.contains('pdf')) return 'pdf';
    if (lower.contains('json')) return 'json';
    return 'bin';
  }

  static String _mediaTypeForMime(String mimeType, String blockType) {
    final lower = mimeType.toLowerCase();
    if (blockType == 'image' || lower.startsWith('image/')) return 'photo';
    if (blockType == 'audio' || lower.startsWith('audio/')) return 'audio';
    if (lower.startsWith('video/')) return 'video';
    return 'document';
  }

  Future<AgentToolResult> _formatToolOrResourceResult({
    required McpServerConfig server,
    required String sourceTool,
    required Map<String, dynamic> rawPayload,
    required bool isError,
  }) async {
    final textParts = <String>[];
    final attachments = <TaskAttachment>[];

    if (rawPayload['structuredContent'] != null) {
      textParts.add(jsonEncode(rawPayload['structuredContent']));
    }

    final items = rawPayload['content'] is List
        ? rawPayload['content'] as List
        : (rawPayload['contents'] is List
            ? rawPayload['contents'] as List
            : const []);

    var attIdx = 0;
    for (final rawItem in items) {
      if (rawItem is! Map) continue;
      final item = Map<String, dynamic>.from(rawItem);
      final type = (item['type']?.toString() ?? '').toLowerCase();

      if (type == 'text' || (type.isEmpty && item['text'] != null)) {
        final t = item['text']?.toString() ?? '';
        if (t.isNotEmpty) textParts.add(t);
      } else if (type == 'resource_link') {
        final uri = item['uri']?.toString() ?? '';
        final name = item['name']?.toString() ?? '';
        textParts.add('[Resource link: ${name.isNotEmpty ? name : uri} ($uri)]');
      } else if (type == 'resource' && item['resource'] is Map) {
        final resObj = Map<String, dynamic>.from(item['resource'] as Map);
        final uri = resObj['uri']?.toString() ?? '';
        if (resObj['text'] != null) {
          textParts.add('[$uri]\n${resObj['text']}');
        } else if (resObj['blob'] != null) {
          final mime = resObj['mimeType']?.toString() ?? 'application/octet-stream';
          final saved = await _persistBinaryAttachment(
            resObj['blob'].toString(),
            mimeType: mime,
            index: attIdx++,
          );
          if (saved != null) {
            attachments.add(
              TaskAttachment(
                path: saved,
                fileName: saved.split('/').last,
                mediaType: _mediaTypeForMime(mime, 'document'),
                mimeType: mime,
                sourceTool: sourceTool,
              ),
            );
            textParts.add('[Saved binary resource $uri -> $saved]');
          } else {
            textParts.add('[Binary resource $uri exceeded 5 MB limit or failed to decode]');
          }
        }
      } else if (type == 'image' || type == 'audio') {
        final data = item['data']?.toString() ?? '';
        final mime = item['mimeType']?.toString() ??
            (type == 'image' ? 'image/png' : 'audio/mpeg');
        final saved = await _persistBinaryAttachment(
          data,
          mimeType: mime,
          index: attIdx++,
        );
        if (saved != null) {
          attachments.add(
            TaskAttachment(
              path: saved,
              fileName: saved.split('/').last,
              mediaType: _mediaTypeForMime(mime, type),
              mimeType: mime,
              sourceTool: sourceTool,
            ),
          );
          textParts.add('[Saved $type attachment -> $saved]');
        } else {
          textParts.add('[$type payload exceeded 5 MB limit or failed to decode]');
        }
      } else if (item['blob'] != null) {
        final mime = item['mimeType']?.toString() ?? 'application/octet-stream';
        final saved = await _persistBinaryAttachment(
          item['blob'].toString(),
          mimeType: mime,
          index: attIdx++,
        );
        if (saved != null) {
          attachments.add(
            TaskAttachment(
              path: saved,
              fileName: saved.split('/').last,
              mediaType: _mediaTypeForMime(mime, 'document'),
              mimeType: mime,
              sourceTool: sourceTool,
            ),
          );
        }
      }
    }

    var combinedText = McpSecretRedactor.scrubText(textParts.join('\n').trim());
    if (combinedText.isEmpty && attachments.isNotEmpty) {
      combinedText = 'Returned ${attachments.length} attachment(s).';
    } else if (combinedText.isEmpty) {
      combinedText = isError
          ? 'MCP tool returned an error with no details.'
          : 'MCP tool completed with empty output.';
    }

    String? spilledRelativePath;
    if (combinedText.length > inlineTextLimitChars) {
      spilledRelativePath = await _spillLargeTextToWorkspace(combinedText);
      final preview = combinedText.substring(0, inlineTextLimitChars);
      combinedText = spilledRelativePath != null
          ? '$preview\n\n...[Output truncated (${combinedText.length} total chars). Use read_file with path "$spilledRelativePath" and offset=$inlineTextLimitChars to inspect the rest.]'
          : '$preview\n\n...[Output truncated at $inlineTextLimitChars chars.]';
    }

    final wrapped =
        '<mcp_untrusted_output server="${server.slug}">\n$combinedText\n</mcp_untrusted_output>';

    return AgentToolResult(
      success: !isError,
      message: wrapped,
      data: {
        'server_slug': server.slug,
        'is_error': isError,
        if (spilledRelativePath != null) 'spilled_path': spilledRelativePath,
        if (attachments.isNotEmpty)
          'attachment_paths': attachments.map((a) => a.path).toList(),
      },
      attachment: attachments.isNotEmpty ? attachments.first : null,
      attachments: attachments,
      isDynamic: true,
    );
  }
}
