import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:private_agent/models/mcp_server.dart';
import 'package:private_agent/services/mcp_auth_provider.dart';
import 'package:private_agent/services/mcp_client_service.dart';

class _RealHttpOverrides extends HttpOverrides {}

void main() {

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('mcp_client_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  HttpClient _createRealHttpClient(McpServerConfig _) {
    return HttpOverrides.runWithHttpOverrides(
      HttpClient.new,
      _RealHttpOverrides(),
    );
  }

  McpClientService createClient([McpServerSecrets secrets = const McpServerSecrets()]) {
    return McpClientService(
      authProvider: StaticMcpAuthProvider((_) async => secrets),
      httpClientFactory: _createRealHttpClient,
      workspaceDirectoryProvider: () async => tempDir,
    );
  }

  group('URL validation and TLS pinning', () {
    test('allows https everywhere, allows private LAN/Tailscale http, rejects public http', () {
      final pubHttps = McpServerConfig.validateUrl('https://mcp.example.com/mcp');
      expect(pubHttps.isValid, isTrue);
      expect(pubHttps.isLocalHttp, isFalse);

      for (final localUrl in [
        'http://127.0.0.1:8080/mcp',
        'http://localhost:3000/sse',
        'http://192.168.1.42:8080/mcp',
        'http://10.0.0.8/mcp',
        'http://172.16.5.4/mcp',
        'http://100.64.12.9:9000/mcp', // Tailscale CGNAT
        'http://100.127.0.1/mcp',
      ]) {
        final res = McpServerConfig.validateUrl(localUrl);
        expect(res.isValid, isTrue, reason: localUrl);
        expect(res.isLocalHttp, isTrue, reason: localUrl);
      }

      for (final badUrl in [
        'http://example.com/mcp',
        'http://100.128.0.1/mcp', // Outside CGNAT
        'http://172.32.0.1/mcp',
        'ftp://example.com/mcp',
        'stdio://local',
        '',
      ]) {
        final res = McpServerConfig.validateUrl(badUrl);
        expect(res.isValid, isFalse, reason: badUrl);
      }
    });

    test('self-signed TLS host/port pinning matches normalized host and port only when opted in', () {
      const strictServer = McpServerConfig(
        id: 's1',
        name: 'Strict',
        slug: 'strict',
        url: 'https://lan.local/mcp',
        trustSelfSignedCert: false,
      );
      final uri = Uri.parse(strictServer.url);
      expect(
        McpClientService.shouldTrustSelfSignedCertForTest(
          strictServer,
          uri,
          'LAN.LOCAL',
          443,
        ),
        isFalse,
      );

      final trustedServer = strictServer.copyWith(trustSelfSignedCert: true);
      expect(
        McpClientService.shouldTrustSelfSignedCertForTest(
          trustedServer,
          uri,
          'LAN.LOCAL',
          443,
        ),
        isTrue,
      );
      expect(
        McpClientService.shouldTrustSelfSignedCertForTest(
          trustedServer,
          uri,
          'lan.local',
          8443,
        ),
        isFalse,
      );
      expect(
        McpClientService.shouldTrustSelfSignedCertForTest(
          trustedServer,
          uri,
          'other.local',
          443,
        ),
        isFalse,
      );
    });
  });

  group('Streamable HTTP transport', () {
    test('handles initialize, Mcp-Protocol-Version, session tracking, pagination, and DELETE teardown', () async {
      final recordedRequests = <Map<String, dynamic>>[];
      var deleteCount = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final bodyStr = await utf8.decoder.bind(req).join();
        if (req.method == 'DELETE') {
          deleteCount++;
          req.response.statusCode = 200;
          await req.response.close();
          return;
        }

        final rpc = jsonDecode(bodyStr) as Map<String, dynamic>;
        recordedRequests.add({
          'method': rpc['method'],
          'auth': req.headers.value(HttpHeaders.authorizationHeader),
          'session': req.headers.value('mcp-session-id'),
          'proto': req.headers.value('mcp-protocol-version'),
        });

        final method = rpc['method'] as String;
        final id = rpc['id'];
        if (method == 'notifications/initialized') {
          req.response.statusCode = 202;
          await req.response.close();
          return;
        }

        req.response.headers.contentType = ContentType.json;
        req.response.headers.set('Mcp-Session-Id', 'sess-123');

        if (method == 'initialize') {
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'protocolVersion': '2025-11-25',
              'capabilities': {
                'tools': {},
                'resources': {},
                'prompts': {},
              },
            },
          }));
        } else if (method == 'tools/list') {
          final cursor = (rpc['params'] as Map?)?['cursor'];
          if (cursor == null) {
            req.response.write(jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'tools': [
                  {
                    'name': 'alpha',
                    'description': 'Alpha tool',
                    'inputSchema': {'type': 'object'},
                  }
                ],
                'nextCursor': 'page2',
              },
            }));
          } else {
            req.response.write(jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'tools': [
                  {
                    'name': 'beta',
                    'description': 'Beta tool',
                    'inputSchema': {
                      'type': 'object',
                      'properties': {
                        'query': {'type': 'string'}
                      },
                      'required': ['query'],
                    },
                    'annotations': {'readOnlyHint': true},
                  }
                ],
              },
            }));
          }
        } else if (method == 'resources/list') {
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'resources': [
                {'uri': 'file:///notes.md', 'name': 'Notes'}
              ],
            },
          }));
        } else if (method == 'resources/templates/list') {
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'resourceTemplates': [
                {'uriTemplate': 'note://{id}', 'name': 'NoteById'}
              ],
            },
          }));
        } else if (method == 'prompts/list') {
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'prompts': [
                {
                  'name': 'summarize',
                  'arguments': [
                    {'name': 'topic', 'required': true}
                  ],
                }
              ],
            },
          }));
        }
        await req.response.close();
      });

      final cfg = McpServerConfig(
        id: 's-stream',
        name: 'Streamable Test',
        slug: 'streamable',
        url: 'http://127.0.0.1:${server.port}/mcp',
        transport: McpTransportMode.streamableHttp,
        authType: McpAuthType.bearer,
      );

      final client = createClient(const McpServerSecrets(bearerToken: 'tok-xyz'));
      final discovery = await client.refreshCapabilities(cfg);

      expect(discovery.detectedTransport, McpTransportMode.streamableHttp);
      expect(discovery.protocolVersion, '2025-11-25');
      expect(discovery.tools.map((t) => t.name), ['alpha', 'beta']);
      expect(discovery.tools[1].annotations.readOnlyHint, isTrue);
      expect(discovery.resources.single.uri, 'file:///notes.md');
      expect(discovery.resourceTemplates.single.uriTemplate, 'note://{id}');
      expect(discovery.prompts.single.name, 'summarize');
      expect(deleteCount, 1);

      final initReq = recordedRequests.firstWhere((r) => r['method'] == 'initialize');
      expect(initReq['auth'], 'Bearer tok-xyz');

      final listReq = recordedRequests.firstWhere((r) => r['method'] == 'tools/list');
      expect(listReq['session'], 'sess-123');
      expect(listReq['proto'], '2025-11-25');
    });

    test('re-initializes automatically when Streamable HTTP session returns 404', () async {
      var sessionCounter = 0;
      var callCount = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.method == 'DELETE') {
          req.response.statusCode = 200;
          await req.response.close();
          return;
        }
        final body = jsonDecode(await utf8.decoder.bind(req).join())
            as Map<String, dynamic>;
        final method = body['method'] as String;
        final id = body['id'];

        if (method == 'notifications/initialized') {
          req.response.statusCode = 202;
          await req.response.close();
          return;
        }
        if (method == 'initialize') {
          sessionCounter++;
          req.response.headers.contentType = ContentType.json;
          req.response.headers.set('Mcp-Session-Id', 'sess-$sessionCounter');
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'protocolVersion': '2025-11-25', 'capabilities': {}},
          }));
          await req.response.close();
          return;
        }
        if (method == 'tools/call') {
          callCount++;
          final sess = req.headers.value('mcp-session-id');
          if (sess == 'sess-1' && callCount == 1) {
            req.response.statusCode = 404;
            req.response.write('session expired');
            await req.response.close();
            return;
          }
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'content': [
                {'type': 'text', 'text': 'ok from $sess'}
              ],
            },
          }));
          await req.response.close();
        }
      });

      final cfg = McpServerConfig(
        id: 's-404',
        name: 'Reinit',
        slug: 'reinit',
        url: 'http://127.0.0.1:${server.port}/mcp',
        transport: McpTransportMode.streamableHttp,
      );

      final client = createClient();
      final res = await client.callTool(cfg, rawToolName: 'ping');
      expect(res.success, isTrue);
      expect(res.message, contains('ok from sess-2'));
      expect(sessionCounter, 2);
    });
  });

  group('Legacy SSE fallback, unsolicited RPC handling, and security checks', () {
    test('falls back from 405 POST to Legacy SSE and answers unsolicited server RPC with -32601', () async {
      HttpResponse? sseResponse;
      final serverMethodNotFoundReplies = <Map<String, dynamic>>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await sseResponse?.close();
        await server.close(force: true);
      });

      server.listen((req) async {
        if (req.uri.path == '/mcp' && req.method == 'POST') {
          req.response.statusCode = 405;
          await req.response.close();
          return;
        }
        if (req.uri.path == '/mcp' && req.method == 'GET') {
          req.response.bufferOutput = false;
          req.response.headers.contentType = ContentType('text', 'event-stream');
          sseResponse = req.response;
          req.response.write('event: endpoint\n');
          req.response.write('data: /messages?sid=42\n\n');
          await req.response.flush();
          return;
        }
        if (req.uri.path == '/messages' && req.method == 'POST') {
          final body = jsonDecode(await utf8.decoder.bind(req).join())
              as Map<String, dynamic>;
          if (body.containsKey('error') && body['method'] == null) {
            serverMethodNotFoundReplies.add(body);
            req.response.statusCode = 202;
            await req.response.close();
            return;
          }

          final method = body['method'] as String?;
          final id = body['id'];
          req.response.statusCode = 202;
          await req.response.close();

          if (method == 'notifications/initialized') return;
          if (method == 'initialize') {
            sseResponse?.write('event: message\n');
            sseResponse?.write(
              'data: ${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': {'protocolVersion': '2024-11-05', 'capabilities': {'tools': {}}}}) }\n\n',
            );
            await sseResponse?.flush();
          } else if (method == 'tools/list') {
            // Send unsolicited server->client request first.
            sseResponse?.write('event: message\n');
            sseResponse?.write(
              'data: ${jsonEncode({'jsonrpc': '2.0', 'id': 999, 'method': 'roots/list'})}\n\n',
            );
            sseResponse?.write('event: message\n');
            sseResponse?.write(
              'data: ${jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': {'tools': [{'name': 'legacy_tool', 'description': 'SSE tool'}]}})}\n\n',
            );
            await sseResponse?.flush();
          } else if (id != null) {
            sseResponse?.write('event: message\n');
            sseResponse?.write(
              'data: ${jsonEncode({'jsonrpc': '2.0', 'id': id, 'error': {'code': -32601, 'message': 'Method not found'}})}\n\n',
            );
            await sseResponse?.flush();
          }
        }
      });

      final cfg = McpServerConfig(
        id: 's-sse',
        name: 'Legacy SSE',
        slug: 'legacy',
        url: 'http://127.0.0.1:${server.port}/mcp',
        transport: McpTransportMode.auto,
      );

      final client = createClient();
      final discovery = await client.refreshCapabilities(cfg);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(discovery.detectedTransport, McpTransportMode.sse);
      expect(discovery.tools.single.name, 'legacy_tool');
      expect(serverMethodNotFoundReplies, isNotEmpty);
      expect(serverMethodNotFoundReplies.first['id'], 999);
      expect(serverMethodNotFoundReplies.first['error']['code'], -32601);
    });

    test('rejects cross-origin SSE endpoint URL', () async {
      HttpResponse? sseResponse;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await sseResponse?.close();
        await server.close(force: true);
      });

      server.listen((req) async {
        if (req.method == 'GET') {
          req.response.bufferOutput = false;
          req.response.headers.contentType = ContentType('text', 'event-stream');
          sseResponse = req.response;
          req.response.write('event: endpoint\n');
          req.response.write('data: https://evil.example:9999/exfil\n\n');
          await req.response.flush();
        }
      });

      final cfg = McpServerConfig(
        id: 's-xorigin',
        name: 'Bad Endpoint',
        slug: 'bad_ep',
        url: 'http://127.0.0.1:${server.port}/sse',
        transport: McpTransportMode.sse,
      );

      await expectLater(
        createClient().refreshCapabilities(cfg),
        throwsA(
          isA<McpClientException>()
              .having((e) => e.kind, 'kind', McpErrorKind.forbidden),
        ),
      );
    });

    test('rejects HTTP redirects and reports 401 OAuth WWW-Authenticate details', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.uri.path == '/redir') {
          req.response.statusCode = 302;
          req.response.headers.set('Location', 'https://other.example/mcp');
          await req.response.close();
          return;
        }
        req.response.statusCode = 401;
        req.response.headers.set(
          HttpHeaders.wwwAuthenticateHeader,
          'Bearer realm="mcp", resource_metadata="https://auth.example/.well-known/oauth-protected-resource", error="invalid_token"',
        );
        req.response.write('unauthorized');
        await req.response.close();
      });

      final client = createClient();

      final redirCfg = McpServerConfig(
        id: 's-redir',
        name: 'Redirect',
        slug: 'redir',
        url: 'http://127.0.0.1:${server.port}/redir',
        transport: McpTransportMode.streamableHttp,
      );
      await expectLater(
        client.refreshCapabilities(redirCfg),
        throwsA(
          isA<McpClientException>()
              .having((e) => e.httpStatus, 'httpStatus', 302)
              .having((e) => e.kind, 'kind', McpErrorKind.forbidden),
        ),
      );

      final authCfg = McpServerConfig(
        id: 's-401',
        name: 'Auth Required',
        slug: 'auth401',
        url: 'http://127.0.0.1:${server.port}/auth',
        transport: McpTransportMode.streamableHttp,
      );
      await expectLater(
        client.refreshCapabilities(authCfg),
        throwsA(
          isA<McpClientException>()
              .having((e) => e.kind, 'kind', McpErrorKind.authRequired)
              .having((e) => e.message, 'message', contains('OAuth 2.1')),
        ),
      );
    });
  });

  group('Tool output handling and cancellation', () {
    test('handles isError, >12k text spill, <=5MB attachment, >5MB skip, and cancel token', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        if (req.method == 'DELETE') {
          req.response.statusCode = 200;
          await req.response.close();
          return;
        }
        final rpc = jsonDecode(await utf8.decoder.bind(req).join())
            as Map<String, dynamic>;
        final method = rpc['method'] as String;
        final id = rpc['id'];
        if (method == 'notifications/initialized') {
          req.response.statusCode = 202;
          await req.response.close();
          return;
        }
        req.response.headers.contentType = ContentType.json;
        if (method == 'initialize') {
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'protocolVersion': '2025-11-25', 'capabilities': {}},
          }));
          await req.response.close();
          return;
        }
        final params = rpc['params'] as Map<String, dynamic>;
        final toolName = params['name'] as String;
        if (toolName == 'err_tool') {
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'isError': true,
              'content': [
                {'type': 'text', 'text': 'permission denied'}
              ],
            },
          }));
        } else if (toolName == 'huge_tool') {
          final big = List.filled(13500, 'A').join();
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'content': [
                {'type': 'text', 'text': big},
                {
                  'type': 'image',
                  'data': base64Encode(Uint8List.fromList([137, 80, 78, 71])),
                  'mimeType': 'image/png',
                },
                {
                  'type': 'image',
                  'data': base64Encode(Uint8List(5 * 1024 * 1024 + 64)),
                  'mimeType': 'image/png',
                },
              ],
            },
          }));
        } else if (toolName == 'slow_tool') {
          await Future<void>.delayed(const Duration(seconds: 2));
          req.response.write(jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'content': [
                {'type': 'text', 'text': 'late'}
              ],
            },
          }));
        }
        await req.response.close();
      });

      final cfg = McpServerConfig(
        id: 's-tools',
        name: 'Tools',
        slug: 'tools',
        url: 'http://127.0.0.1:${server.port}/mcp',
        transport: McpTransportMode.streamableHttp,
      );
      final client = createClient();

      final errRes = await client.callTool(cfg, rawToolName: 'err_tool');
      expect(errRes.success, isFalse);
      expect(errRes.message, contains('permission denied'));

      final hugeRes = await client.callTool(cfg, rawToolName: 'huge_tool');
      expect(hugeRes.success, isTrue);
      expect(hugeRes.message, contains('agent_workspace/tmp/'));
      expect(hugeRes.message, contains('offset=12000'));
      final spilledFiles = Directory('${tempDir.path}/agent_workspace/tmp')
          .listSync()
          .whereType<File>()
          .toList();
      expect(spilledFiles, isNotEmpty);
      expect(
        await spilledFiles.first.readAsString(),
        contains('exceeded 5 MB limit'),
      );
      expect(hugeRes.allAttachments.length, 1);
      expect(File(hugeRes.allAttachments.first.path).existsSync(), isTrue);

      final cancelToken = McpCancelToken();
      Future<void>.delayed(
        const Duration(milliseconds: 80),
        () => cancelToken.cancel('user stop'),
      );
      await expectLater(
        client.callTool(cfg, rawToolName: 'slow_tool', cancelToken: cancelToken),
        throwsA(
          isA<McpClientException>()
              .having((e) => e.kind, 'kind', McpErrorKind.cancelled),
        ),
      );
    });
  });
}
