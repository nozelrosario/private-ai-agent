import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:private_agent/models/agent_persona.dart';
import 'package:private_agent/models/custom_skill.dart';
import 'package:private_agent/models/mcp_server.dart';
import 'package:private_agent/models/transfer_bundle.dart';
import 'package:private_agent/services/custom_skill_service.dart';
import 'package:private_agent/services/mcp_server_service.dart';
import 'package:private_agent/services/persona_memory_service.dart';
import 'package:private_agent/services/persona_service.dart';
import 'package:private_agent/services/routine_service.dart';
import 'package:private_agent/services/transfer_bundle_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final skillService = CustomSkillService();
  final personaService = PersonaService();
  final routineService = RoutineService();
  final memoryService = PersonaMemoryService();
  final mcpService = McpServerService();

  setUp(() {
    memoryService.configureForTest(skipDiskIo: true);
    routineService.configureForTest(initialRoutines: const [], skipDiskIo: true);
  });

  tearDown(() {
    skillService.configureForTest(initialSkills: const [], skipDiskIo: true);
    personaService.configureForTest(initialPersonas: const [], skipDiskIo: true);
    routineService.configureForTest(initialRoutines: const [], skipDiskIo: true);
    mcpService.configureForTest(
      mcpEnabled: false,
      allowBackground: false,
      initialServers: const [],
      initialSecrets: const {},
      skipDiskIo: true,
    );
  });

  test('exports required_mcp_tools metadata while never leaking server URLs or credentials', () {
    const secret = 'ghp_bundle_secret_should_never_export';
    const srv = McpServerConfig(
      id: 'srv_gh',
      name: 'GitHub MCP',
      slug: 'gh',
      url: 'https://private.corp.example/mcp',
      authType: McpAuthType.bearer,
      cachedTools: [
        McpToolDescriptor(name: 'create_issue'),
      ],
    );
    mcpService.configureForTest(
      mcpEnabled: true,
      initialServers: const [srv],
      initialSecrets: const {'srv_gh': McpServerSecrets(bearerToken: secret)},
    );

    final ghSkill = CustomSkill(
      id: 'sk_gh',
      name: 'File GH Issue',
      description: 'Creates issue via MCP',
      steps: [
        RecipeStep(
          stepNumber: 1,
          instruction: 'Create issue',
          actionTypeHint: 'mcp__gh__create_issue',
        ),
      ],
    );
    final devPersona = AgentPersona(
      id: 'p_dev',
      name: 'Dev Persona',
      description: 'Dev',
      systemPromptModifier: 'Use GitHub MCP',
      assignedSkillIds: const ['sk_gh'],
      mcpScopeMode: McpPersonaScopeMode.custom,
      allowedMcpServerIds: const ['srv_gh'],
      allowedMcpTools: const ['mcp__gh__create_issue'],
    );

    skillService.configureForTest(initialSkills: [ghSkill], skipDiskIo: true);
    personaService.configureForTest(
      initialPersonas: [devPersona],
      activePersonaId: 'p_dev',
      skipDiskIo: true,
    );

    final transfer = TransferBundleService(
      skillService: skillService,
      personaService: personaService,
      routineService: routineService,
      memoryService: memoryService,
      mcpServerService: mcpService,
    );

    final selection = transfer.resolveExportDependencies(
      directSkillIds: const {},
      directPersonaIds: const {'p_dev'},
      directRoutineIds: const {},
    );
    final bundle = transfer.buildBundle(selection);
    final rawJson = bundle.toPrettyJson();

    expect(rawJson, isNot(contains(secret)));
    expect(rawJson, isNot(contains('private.corp.example')));
    expect(bundle.requiredMcpTools.any((r) => r.serverSlug == 'gh' && r.toolName == 'create_issue'), isTrue);
  });

  test('detects missing MCP requirements on import and surfaces MCP scope diffs', () {
    const srv = McpServerConfig(
      id: 'srv_gh',
      name: 'GitHub MCP',
      slug: 'gh',
      url: 'https://api.githubcopilot.com/mcp/',
      cachedTools: [McpToolDescriptor(name: 'create_issue')],
    );

    // Local device has local p_dev with inheritGlobal and NO 'gh' server installed.
    final localDev = AgentPersona(
      id: 'p_dev',
      name: 'Dev Persona',
      description: 'Dev',
      systemPromptModifier: 'Local prompt',
      mcpScopeMode: McpPersonaScopeMode.inheritGlobal,
    );
    skillService.configureForTest(initialSkills: const [], skipDiskIo: true);
    personaService.configureForTest(
      initialPersonas: [localDev],
      activePersonaId: 'p_dev',
      skipDiskIo: true,
    );
    mcpService.configureForTest(mcpEnabled: false, initialServers: const []);

    final transfer = TransferBundleService(
      skillService: skillService,
      personaService: personaService,
      routineService: routineService,
      memoryService: memoryService,
      mcpServerService: mcpService,
    );

    final incomingBundleJson = jsonEncode({
      'schema': TransferBundle.currentSchema,
      'exported_at': DateTime.now().toIso8601String(),
      'skills': [
        CustomSkill(
          id: 'sk_gh',
          name: 'File GH Issue',
          description: 'Creates issue',
          steps: [
            RecipeStep(
              stepNumber: 1,
              instruction: 'Create issue',
              actionTypeHint: 'mcp__gh__create_issue',
            ),
          ],
        ).toJson(),
      ],
      'personas': [
        AgentPersona(
          id: 'p_dev',
          name: 'Dev Persona',
          description: 'Dev',
          systemPromptModifier: 'Local prompt',
          mcpScopeMode: McpPersonaScopeMode.custom,
          allowedMcpServerIds: const ['srv_gh'],
          mcpUsageGuidance: 'Prefer GitHub MCP tools for issues.',
        ).toJson(),
      ],
      'routines': const [],
      'required_mcp_tools': [
        const McpToolRequirement(
          serverSlug: 'gh',
          serverName: 'GitHub MCP',
          toolName: 'create_issue',
          sourceType: 'skill',
          sourceId: 'sk_gh',
          sourceName: 'File GH Issue',
        ).toJson(),
      ],
    });

    final plan = transfer.analyzeBundleJson(incomingBundleJson);
    expect(plan.missingMcpRequirements, isNotEmpty);
    expect(plan.missingMcpRequirements.first.serverSlug, 'gh');

    // Diff lines for p_dev must mention MCP scope change.
    final devReview = plan.personaReviews.single;
    expect(devReview.hasConflict, isTrue);
    expect(
      devReview.diffLines.any((l) => l.toLowerCase().contains('mcp scope')),
      isTrue,
    );
    expect(
      devReview.diffLines.any((l) => l.contains('MCP usage guidance modified')),
      isTrue,
    );

    // Deselecting sk_gh and skipping p_dev removes missing MCP warnings dynamically.
    plan.skillReviews.single.isSelected = false;
    devReview.conflictAction = ImportConflictAction.skip;
    expect(transfer.findMissingMcpRequirements(plan), isEmpty);

    // Enabling the server satisfies the skill tool requirement.
    mcpService.configureForTest(mcpEnabled: true, initialServers: const [srv]);
    plan.skillReviews.single.isSelected = true;
    expect(transfer.findMissingMcpRequirements(plan), isEmpty);
  });

  test('parses legacy TransferBundle JSON without MCP fields cleanly', () {
    skillService.configureForTest(initialSkills: const [], skipDiskIo: true);
    personaService.configureForTest(
      initialPersonas: [
        AgentPersona(
          id: 'general_assistant',
          name: 'General',
          description: 'Default',
          systemPromptModifier: 'Help user',
        ),
      ],
      activePersonaId: 'general_assistant',
      skipDiskIo: true,
    );

    final transfer = TransferBundleService(
      skillService: skillService,
      personaService: personaService,
      routineService: routineService,
      memoryService: memoryService,
      mcpServerService: mcpService,
    );

    final legacyJson = jsonEncode({
      'schema': TransferBundle.currentSchema,
      'skills': [
        CustomSkill(
          id: 'sk_legacy',
          name: 'Legacy Skill',
          description: 'No MCP',
        ).toJson(),
      ],
      'personas': [
        {
          'id': 'p_legacy',
          'name': 'Legacy Persona',
          'description': 'Legacy',
          'system_prompt_modifier': 'Legacy prompt',
          'assigned_skill_ids': ['sk_legacy'],
        }
      ],
      'routines': const [],
    });

    final plan = transfer.analyzeBundleJson(legacyJson);
    expect(plan.personaReviews.single.item.mcpScopeMode, McpPersonaScopeMode.inheritGlobal);
    expect(plan.missingMcpRequirements, isEmpty);
  });
}
