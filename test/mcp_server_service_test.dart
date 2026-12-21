import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:private_agent/models/mcp_server.dart';
import 'package:private_agent/services/mcp_auth_provider.dart';
import 'package:private_agent/services/mcp_client_service.dart';
import 'package:private_agent/services/mcp_server_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  final service = McpServerService();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('mcp_server_service_test_');
    service.configureForTest(
      directoryProvider: () async => tempDir,
      skipDiskIo: false,
      initialized: false,
    );
  });

  tearDown(() async {
    service.configureForTest(
      mcpEnabled: false,
      allowBackground: false,
      initialServers: const [],
      initialSecrets: const {},
      skipDiskIo: true,
    );
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('defaults to disabled flags and persists separated server & secret files atomically', () async {
    await service.init();
    expect(service.mcpEnabled, isFalse);
    expect(service.allowMcpInBackground, isFalse);
    expect(service.promptToolCap, 20);
    expect(service.servers, isEmpty);

    await service.setMcpEnabled(true);
    await service.setAllowMcpInBackground(true);
    await service.setPromptToolCap(35);

    final created = await service.upsertServer(
      const McpServerConfig(
        id: 'srv_1',
        name: 'GitHub Workspace',
        slug: '',
        url: 'https://api.githubcopilot.com/mcp/',
        authType: McpAuthType.bearer,
        exposeGlobally: true,
      ),
      newSecrets: const McpServerSecrets(bearerToken: 'ghp_super_secret_token'),
      replaceSecrets: true,
    );

    expect(created.slug, 'github_workspace');
    expect(service.hasStoredSecrets('srv_1'), isTrue);

    final serversFile = File('${tempDir.path}/mcp_servers.json');
    final secretsFile = File('${tempDir.path}/mcp_secrets.json');
    expect(serversFile.existsSync(), isTrue);
    expect(secretsFile.existsSync(), isTrue);

    final serversRaw = await serversFile.readAsString();
    expect(serversRaw, isNot(contains('ghp_super_secret_token')));
    final secretsRaw = await secretsFile.readAsString();
    expect(secretsRaw, contains('ghp_super_secret_token'));

    // Test reload via init(forceReload: true) after simulating external pref update.
    SharedPreferences.setMockInitialValues({
      McpServerService.prefMcpEnabled: false,
      McpServerService.prefMcpAllowBackground: true,
      McpServerService.prefMcpPromptToolCap: 12,
    });
    await service.init(forceReload: true);
    expect(service.mcpEnabled, isFalse);
    expect(service.allowMcpInBackground, isTrue);
    expect(service.promptToolCap, 12);
    expect(service.servers.single.slug, 'github_workspace');
    expect((await service.getSecrets('srv_1')).bearerToken, 'ghp_super_secret_token');
  });

  test('quarantines corrupt mcp_servers.json and mcp_secrets.json files cleanly', () async {
    await File('${tempDir.path}/mcp_servers.json').writeAsString('{broken json');
    await File('${tempDir.path}/mcp_secrets.json').writeAsString('{also broken');

    await service.init(forceReload: true);
    expect(service.servers, isEmpty);

    final files = tempDir.listSync().map((e) => e.path).toList();
    expect(
      files.any((p) => p.contains('mcp_servers.json.corrupt.')),
      isTrue,
    );
    expect(
      files.any((p) => p.contains('mcp_secrets.json.corrupt.')),
      isTrue,
    );
  });

  test('enforces slug immutability, handles slug collisions, and scrubs secrets on auth changes', () async {
    await service.init();
    final first = await service.upsertServer(
      const McpServerConfig(
        id: 'id_1',
        name: 'Linear',
        slug: '',
        url: 'https://mcp.linear.app/mcp',
        authType: McpAuthType.bearer,
      ),
      newSecrets: const McpServerSecrets(bearerToken: 'lin_tok_1'),
      replaceSecrets: true,
    );
    final second = await service.upsertServer(
      const McpServerConfig(
        id: 'id_2',
        name: 'Linear',
        slug: '',
        url: 'https://mcp.linear.app/mcp',
      ),
    );
    expect(first.slug, 'linear');
    expect(second.slug, 'linear_2');

    // Rename id_1 must keep original immutable slug 'linear'.
    final renamed = await service.upsertServer(
      first.copyWith(name: 'Linear Prod', slug: 'attempted_change'),
    );
    expect(renamed.slug, 'linear');
    // Omitting newSecrets preserves existing credentials on same authType.
    expect((await service.getSecrets('id_1')).bearerToken, 'lin_tok_1');

    // Switching authType to apiKey without supplying new secrets clears stale bearer secret.
    await service.upsertServer(
      renamed.copyWith(authType: McpAuthType.apiKey),
    );
    expect(service.hasStoredSecrets('id_1'), isFalse);

    // Restoring bearer then switching to none deletes secret.
    await service.upsertServer(
      renamed.copyWith(authType: McpAuthType.bearer),
      newSecrets: const McpServerSecrets(bearerToken: 'lin_tok_2'),
      replaceSecrets: true,
    );
    expect(service.hasStoredSecrets('id_1'), isTrue);

    await service.upsertServer(
      renamed.copyWith(authType: McpAuthType.none),
    );
    expect(service.hasStoredSecrets('id_1'), isFalse);
  });

  test('sanitizes long/special tool names deterministically within 64 chars and resolves bidirectional targets', () async {
    await service.init();
    final longRaw =
        'extremely.verbose/namespace:operation_with_lots_of_characters_that_exceed_limit';
    final server = await service.upsertServer(
      const McpServerConfig(
        id: 'srv_tool_map',
        name: 'Tool Mapper',
        slug: 'mapper',
        url: 'https://tools.example.com/mcp',
        authType: McpAuthType.bearer,
      ),
      newSecrets: const McpServerSecrets(bearerToken: 'mapper_secret_999'),
      replaceSecrets: true,
    );
    await service.updateServerCapabilities(
      server.id,
      McpCapabilitiesDiscovery(
        detectedTransport: McpTransportMode.streamableHttp,
        protocolVersion: '2025-11-25',
        tools: [
          McpToolDescriptor(name: longRaw),
          const McpToolDescriptor(name: 'foo bar'),
          const McpToolDescriptor(name: 'foo:bar'),
        ],
      ),
    );

    final updated = service.getById(server.id)!;
    final expLong = service.exposedNameFor(updated, longRaw);
    final exp1 = service.exposedNameFor(updated, 'foo bar');
    final exp2 = service.exposedNameFor(updated, 'foo:bar');

    expect(expLong.length, lessThanOrEqualTo(64));
    expect(RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(expLong), isTrue);
    expect(exp1, isNot(equals(exp2)));

    final targetLong = service.resolveToolTarget(expLong);
    expect(targetLong?.tool.name, longRaw);
    final targetRaw = service.resolveToolTarget('mcp__mapper__foo bar');
    expect(targetRaw?.tool.name, 'foo bar');
    expect(McpSecretRedactor.scrubText('Bearer mapper_secret_999'), 'Bearer [REDACTED]');
  });
}
