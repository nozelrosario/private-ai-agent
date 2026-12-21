import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:private_agent/models/agent_persona.dart';
import 'package:private_agent/models/custom_skill.dart';
import 'package:private_agent/models/mcp_server.dart';
import 'package:private_agent/models/persona_memory.dart';
import 'package:private_agent/screens/home_screen.dart';
import 'package:private_agent/screens/mcp_server_inspector_screen.dart';
import 'package:private_agent/screens/mcp_server_sheet.dart';
import 'package:private_agent/screens/mcp_servers_screen.dart';
import 'package:private_agent/screens/persona_editor_screen.dart';
import 'package:private_agent/screens/settings_screen.dart';
import 'package:private_agent/screens/skill_editor_screen.dart';
import 'package:private_agent/screens/skills_personas_screen.dart';
import 'package:private_agent/widgets/compact_hub_ui.dart';
import 'package:private_agent/services/action_handler.dart';
import 'package:private_agent/services/ai_service.dart';
import 'package:private_agent/services/custom_skill_service.dart';
import 'package:private_agent/services/mcp_server_service.dart';
import 'package:private_agent/services/persona_memory_service.dart';
import 'package:private_agent/services/persona_service.dart';
import 'package:private_agent/services/routine_service.dart';
import 'package:private_agent/services/screen_automation_service.dart';
import 'package:private_agent/services/shizuku_service.dart';
import 'package:private_agent/services/telegram_service.dart';

class _ConfiguredStubAiService extends AiService {
  @override
  bool get isConfigured => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accessibilityChannel = MethodChannel('com.privateagent/accessibility');
  const permissionsChannel = MethodChannel(
    'flutter.baseflow.com/permissions/methods',
  );
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory tempDir;
  final mcpService = McpServerService();
  final skillService = CustomSkillService();
  final personaService = PersonaService();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('mcp_ui_test_');

    skillService.configureForTest(
      initialSkills: const [],
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );
    personaService.configureForTest(
      initialPersonas: [
        AgentPersona(
          id: 'general_assistant',
          name: 'General Assistant',
          description: 'Default',
          isDefault: true,
        ),
      ],
      activePersonaId: 'general_assistant',
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (_) async => tempDir.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(accessibilityChannel, (call) async {
      if (call.method == 'isServiceRunning' ||
          call.method == 'isAccessibilityPermissionEnabled' ||
          call.method == 'isOverlayPermissionGranted') {
        return false;
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionsChannel, (call) async {
      if (call.method == 'checkPermissionStatus') return 0;
      return <int, int>{};
    });
  });

  tearDown(() async {
    mcpService.configureForTest(
      mcpEnabled: false,
      allowBackground: false,
      initialServers: const [],
      initialSecrets: const {},
      skipDiskIo: true,
    );
    skillService.configureForTest(initialSkills: const [], skipDiskIo: true);
    personaService.configureForTest(initialPersonas: const [], skipDiskIo: true);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(accessibilityChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionsChannel, null);

    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  testWidgets('SettingsScreen pushes McpServersScreen cleanly without ListView inside SettingsScreen', (tester) async {
    mcpService.configureForTest(mcpEnabled: false, skipDiskIo: true);
    final ai = AiService();
    final shizuku = ShizukuService();
    final screenAuto = ScreenAutomationService();
    final telegram = TelegramService(ActionHandler(), ai);

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          aiService: ai,
          shizukuService: shizuku,
          screenAutomationService: screenAuto,
          telegramService: telegram,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(ListView), findsNothing);
    final tile = find.text('Configure MCP Servers');
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await tester.pumpAndSettle();

    expect(find.byType(McpServersScreen), findsOneWidget);
  });

  testWidgets('McpServersScreen toggles switches and Edit preserves stored secrets when blank', (tester) async {
    const server = McpServerConfig(
      id: 'srv_ui',
      name: 'Home Lab',
      slug: 'homelab',
      url: 'http://192.168.1.40:8080/mcp',
      authType: McpAuthType.bearer,
      cachedTools: [McpToolDescriptor(name: 'ping')],
    );
    mcpService.configureForTest(
      mcpEnabled: false,
      allowBackground: false,
      initialServers: const [server],
      initialSecrets: const {
        'srv_ui': McpServerSecrets(bearerToken: 'secret_keep_me'),
      },
      skipDiskIo: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: McpServersScreen(serverService: mcpService),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.byType(AppBarActionPill), findsOneWidget);
    expect(find.text('New'), findsOneWidget);
    expect(find.text('Home Lab'), findsOneWidget);
    expect(find.text('LAN HTTP'), findsOneWidget);

    await tester.tap(find.text('Enable MCP Client'));
    await tester.pumpAndSettle();
    expect(mcpService.mcpEnabled, isTrue);

    await tester.tap(find.text('Allow MCP in Background Routines'));
    await tester.pumpAndSettle();
    expect(mcpService.allowMcpInBackground, isTrue);

    // Edit server name without re-entering bearer token -> preserves secret.
    final editBtn = find.text('Edit');
    await tester.ensureVisible(editBtn);
    await tester.tap(editBtn);
    await tester.pumpAndSettle();

    final nameField = find.widgetWithText(TextField, 'Home Lab');
    expect(nameField, findsOneWidget);
    await tester.enterText(nameField, 'Home Lab Renamed');
    await tester.pumpAndSettle();

    final saveBtn = find.text('Save Changes');
    await tester.ensureVisible(saveBtn);
    await tester.tap(saveBtn);
    await tester.pumpAndSettle();

    expect(mcpService.getById('srv_ui')?.name, 'Home Lab Renamed');
    expect(mcpService.getById('srv_ui')?.slug, 'homelab');
    expect((await mcpService.getSecrets('srv_ui')).bearerToken, 'secret_keep_me');
  });

  testWidgets('McpServerInspectorScreen toggles tool policy and imports prompt as CustomSkill', (tester) async {
    const server = McpServerConfig(
      id: 'srv_insp',
      name: 'Docs MCP',
      slug: 'docs',
      url: 'https://docs.example.com/mcp',
      cachedTools: [
        McpToolDescriptor(name: 'search_docs', description: 'Search repository docs'),
      ],
      cachedPrompts: [
        McpPromptDescriptor(
          name: 'release_notes',
          description: 'Generate release summary',
          arguments: [McpPromptArgument(name: 'tag', required: true)],
        ),
      ],
    );
    mcpService.configureForTest(
      mcpEnabled: true,
      initialServers: const [server],
      skipDiskIo: true,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: McpServerInspectorScreen(
          serverId: 'srv_insp',
          serverService: mcpService,
          skillService: skillService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('search_docs'), findsOneWidget);
    expect(find.text('mcp__docs__search_docs'), findsOneWidget);

    await tester.tap(find.text('Background OK'));
    await tester.pumpAndSettle();
    expect(
      mcpService.getById('srv_insp')?.perToolAllowInBackground['search_docs'],
      isTrue,
    );

    await tester.tap(find.text('Prompts (1)'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Import as Skill'));
    await tester.pumpAndSettle();

    final skills = skillService.getAllSkills(includeDisabled: true);
    expect(
      skills.any(
        (s) =>
            s.steps.isNotEmpty &&
            s.steps.first.actionTypeHint == SkillActionTypes.mcpGetPrompt,
      ),
      isTrue,
    );
  });

  testWidgets('SkillEditorScreen handles disabled/missing mcp__ step in dropdown without assertion crash', (tester) async {
    mcpService.configureForTest(
      mcpEnabled: false,
      initialServers: const [],
      skipDiskIo: true,
    );

    final skill = CustomSkill(
      id: 'sk_stale_mcp',
      name: 'Stale MCP Skill',
      description: 'References unconfigured MCP tool',
      steps: [
        RecipeStep(
          stepNumber: 1,
          instruction: 'Invoke stale MCP tool step',
          actionTypeHint: 'mcp__missing_srv__stale_tool',
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        home: SkillEditorScreen(skillToEdit: skill),
      ),
    );
    await tester.pumpAndSettle();

    final stepTile = find.text('Invoke stale MCP tool step');
    await tester.ensureVisible(stepTile);
    await tester.tap(stepTile);
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      find.textContaining('MCP: missing_srv / stale_tool'),
      findsOneWidget,
    );
  });

  testWidgets('PersonaEditorScreen renders Scoped MCP Servers & Tools card', (tester) async {
    mcpService.configureForTest(
      mcpEnabled: true,
      initialServers: const [
        McpServerConfig(
          id: 'srv_pe',
          name: 'Linear',
          slug: 'linear',
          url: 'https://mcp.linear.app/mcp',
          cachedTools: [McpToolDescriptor(name: 'list_issues')],
        ),
      ],
      skipDiskIo: true,
    );

    final persona = AgentPersona(
      id: 'p_mcp_edit',
      name: 'Linear Agent',
      description: 'Manages issues',
      systemPromptModifier: 'Be concise',
      mcpScopeMode: McpPersonaScopeMode.custom,
      allowedMcpServerIds: const ['srv_pe'],
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PersonaEditorScreen(
          personaToEdit: persona,
          aiService: AiService(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final mcpCardTitle = find.text('Scoped MCP Servers & Tools');
    await tester.ensureVisible(mcpCardTitle);
    expect(mcpCardTitle, findsOneWidget);
    await tester.tap(mcpCardTitle);
    await tester.pumpAndSettle();

    expect(find.text('Linear'), findsOneWidget);
    expect(find.text('1 MCP tools active now'), findsOneWidget);

    final autoFillBtn = find.text('Auto-Fill');
    await tester.ensureVisible(autoFillBtn);
    await tester.tap(autoFillBtn);
    await tester.pumpAndSettle();
    expect(find.textContaining('mcp__linear__list_issues'), findsWidgets);
  });

  testWidgets(
      'HomeDrawerNavMenu places MCP Servers beside Hub and AppBar New pill opens McpServerSheet',
      (tester) async {
    mcpService.configureForTest(mcpEnabled: false, skipDiskIo: true);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Drawer(
              child: ListView(
                children: [
                  HomeDrawerNavMenu(
                    textStyle: const TextStyle(fontSize: 13.5),
                    iconColor: Colors.grey,
                    onOpenHub: () {},
                    onOpenMcpServers: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              McpServersScreen(serverService: mcpService),
                        ),
                      );
                    },
                    onOpenHistory: () {},
                    onOpenSettings: () {},
                    onOpenAbout: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final tiles = tester.widgetList<ListTile>(find.byType(ListTile)).toList();
    expect(tiles.length, 5);
    expect((tiles[0].title as Text).data, 'Personas & Skills Hub');
    expect((tiles[1].title as Text).data, 'MCP Servers');
    expect(find.byIcon(Icons.hub_outlined), findsOneWidget);

    await tester.tap(find.text('MCP Servers'));
    await tester.pumpAndSettle();

    expect(find.byType(McpServersScreen), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.byType(AppBarActionPill), findsOneWidget);

    await tester.tap(find.widgetWithText(AppBarActionPill, 'New'));
    await tester.pumpAndSettle();
    expect(find.byType(McpServerSheet), findsOneWidget);
    expect(find.text('Add MCP Server'), findsNWidgets(2));
  });

  testWidgets('SkillsPersonasScreen Hub Actions 3-dot menu omits MCP Servers',
      (tester) async {
    PersonaMemoryService().configureForTest(
      initialMemories: {
        'general_assistant': PersonaMemoryState(personaId: 'general_assistant'),
      },
      skipDiskIo: true,
    );
    RoutineService().configureForTest(
      initialRoutines: const [],
      skipDiskIo: true,
    );
    addTearDown(() {
      PersonaMemoryService().configureForTest(
        initialMemories: const {},
        skipDiskIo: true,
      );
      RoutineService().configureForTest(
        initialRoutines: const [],
        skipDiskIo: true,
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SkillsPersonasScreen(aiService: _ConfiguredStubAiService()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.more_vert_rounded));
    await tester.pumpAndSettle();
    expect(find.text('MCP Servers...'), findsNothing);
    expect(find.text('Export Bundle...'), findsOneWidget);
    expect(find.text('Import Bundle...'), findsOneWidget);
  });
}
