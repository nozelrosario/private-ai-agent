import 'dart:convert';

import 'package:flutter/material.dart';

import '../models/custom_skill.dart';
import '../models/mcp_server.dart';
import '../services/custom_skill_service.dart';
import '../services/mcp_auth_provider.dart';
import '../services/mcp_client_service.dart';
import '../services/mcp_server_service.dart';
import '../widgets/compact_hub_ui.dart';

/// Three-tab inspector (**Tools**, **Resources**, **Prompts**) for an
/// [McpServerConfig] allowing live discovery refresh, per-tool policy tuning,
/// ad-hoc tool/resource/prompt testing, and 1-tap Prompt-to-Skill import.
class McpServerInspectorScreen extends StatefulWidget {
  final String serverId;
  final McpServerService? serverService;
  final McpClientService? clientService;
  final CustomSkillService? skillService;

  const McpServerInspectorScreen({
    super.key,
    required this.serverId,
    this.serverService,
    this.clientService,
    this.skillService,
  });

  @override
  State<McpServerInspectorScreen> createState() =>
      _McpServerInspectorScreenState();
}

class _McpServerInspectorScreenState extends State<McpServerInspectorScreen> {
  late final McpServerService _serverService;
  late final McpClientService _clientService;
  late final CustomSkillService _skillService;
  bool _isRefreshing = false;

  @override
  void initState() {
    super.initState();
    _serverService = widget.serverService ?? McpServerService();
    _clientService = widget.clientService ??
        McpClientService(authProvider: _serverService.createAuthProvider());
    _skillService = widget.skillService ?? CustomSkillService();
    _serverService.settingsChangedNotifier.addListener(_onServiceChanged);
  }

  @override
  void dispose() {
    _serverService.settingsChangedNotifier.removeListener(_onServiceChanged);
    super.dispose();
  }

  void _onServiceChanged() {
    if (mounted) setState(() {});
  }

  McpServerConfig? get _server => _serverService.getById(widget.serverId);

  Future<void> _refreshCapabilities() async {
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    try {
      final res = await _serverService.refreshServer(
        widget.serverId,
        client: _clientService,
      );
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      if (res.success && res.discovery != null) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              'Refreshed: ${res.discovery!.tools.length} tools, '
              '${res.discovery!.resources.length} resources, '
              '${res.discovery!.prompts.length} prompts.',
            ),
          ),
        );
      } else {
        messenger.showSnackBar(
          SnackBar(
            content: Text(res.errorMessage ?? 'Failed to refresh server.'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isRefreshing = false);
    }
  }

  Future<void> _showResultPreviewDialog({
    required String title,
    required String body,
    List<String> attachmentPaths = const [],
  }) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 15.5)),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                SelectableText(
                  McpSecretRedactor.scrubText(body),
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                  ),
                ),
                if (attachmentPaths.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Saved Attachments:',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
                  ),
                  const SizedBox(height: 4),
                  for (final path in attachmentPaths)
                    SelectableText(
                      path,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _showToolTestDialog(
    McpServerConfig server,
    McpToolDescriptor tool,
  ) async {
    final argsController = TextEditingController(text: '{}');
    String? errorMsg;
    bool running = false;

    try {
      await showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: Text(
              'Test Tool: ${tool.name}',
              style: const TextStyle(fontSize: 15.5),
            ),
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Exposed action: ${_serverService.exposedNameFor(server, tool.name)}',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: argsController,
                    maxLines: 6,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'JSON Arguments',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (errorMsg != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      errorMsg!,
                      style: const TextStyle(fontSize: 12, color: Colors.red),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: running ? null : () => Navigator.of(ctx).pop(),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: running
                    ? null
                    : () async {
                        Map<String, dynamic> decodedArgs;
                        try {
                          final raw = argsController.text.trim().isEmpty
                              ? '{}'
                              : argsController.text.trim();
                          final parsed = jsonDecode(raw);
                          if (parsed is! Map) {
                            setDialogState(() {
                              errorMsg = 'Arguments must be a JSON object.';
                            });
                            return;
                          }
                          decodedArgs = Map<String, dynamic>.from(parsed);
                        } catch (e) {
                          setDialogState(() {
                            errorMsg = 'Invalid JSON: $e';
                          });
                          return;
                        }

                        setDialogState(() {
                          errorMsg = null;
                          running = true;
                        });
                        try {
                          final res = await _clientService.callTool(
                            server,
                            rawToolName: tool.name,
                            arguments: decodedArgs,
                          );
                          if (!ctx.mounted) return;
                          Navigator.of(ctx).pop();
                          if (!mounted) return;
                          await _showResultPreviewDialog(
                            title: res.success
                                ? 'Result: ${tool.name}'
                                : 'Tool Error: ${tool.name}',
                            body: res.message,
                            attachmentPaths: res.allAttachments
                                .map((a) => '${a.path} (${a.mimeType ?? a.mediaType})')
                                .toList(),
                          );
                        } catch (e) {
                          if (!ctx.mounted) return;
                          setDialogState(() {
                            running = false;
                            errorMsg = McpSecretRedactor.scrubText(e.toString());
                          });
                        }
                      },
                child: running
                    ? const SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Run Tool'),
              ),
            ],
          ),
        ),
      );
    } finally {
      argsController.dispose();
    }
  }

  Future<void> _readResource(
    McpServerConfig server, {
    required String initialUri,
    bool promptForUri = false,
  }) async {
    var targetUri = initialUri;
    if (promptForUri) {
      final controller = TextEditingController(text: initialUri);
      final submitted = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Read Resource URI', style: TextStyle(fontSize: 15)),
          content: TextField(
            controller: controller,
            decoration: const InputDecoration(
              labelText: 'Resource URI',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
              child: const Text('Read'),
            ),
          ],
        ),
      );
      controller.dispose();
      if (submitted == null || submitted.isEmpty) return;
      targetUri = submitted;
    }

    try {
      final res = await _clientService.readResource(server, uri: targetUri);
      if (!mounted) return;
      await _showResultPreviewDialog(
        title: 'Resource: $targetUri',
        body: res.message,
        attachmentPaths: res.allAttachments
            .map((a) => '${a.path} (${a.mimeType ?? a.mediaType})')
            .toList(),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(McpSecretRedactor.scrubText(e.toString()))),
      );
    }
  }

  Future<void> _previewPrompt(
    McpServerConfig server,
    McpPromptDescriptor prompt,
  ) async {
    final argControllers = {
      for (final a in prompt.arguments) a.name: TextEditingController(),
    };

    try {
      Map<String, String>? argsToUse = {};
      if (prompt.arguments.isNotEmpty) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(
              'Prompt: ${prompt.name}',
              style: const TextStyle(fontSize: 15),
            ),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final arg in prompt.arguments) ...[
                      TextField(
                        controller: argControllers[arg.name],
                        decoration: InputDecoration(
                          labelText: arg.required ? '${arg.name} *' : arg.name,
                          helperText:
                              arg.description.isEmpty ? null : arg.description,
                          border: const OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('Fetch Prompt'),
              ),
            ],
          ),
        );
        if (confirmed != true) return;
        argsToUse = {
          for (final entry in argControllers.entries)
            if (entry.value.text.trim().isNotEmpty)
              entry.key: entry.value.text.trim(),
        };
      }

      final result = await _clientService.getPrompt(
        server,
        name: prompt.name,
        arguments: argsToUse,
      );
      if (!mounted) return;
      const encoder = JsonEncoder.withIndent('  ');
      await _showResultPreviewDialog(
        title: 'Prompt: ${prompt.name}',
        body: encoder.convert(result),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(McpSecretRedactor.scrubText(e.toString()))),
      );
    } finally {
      for (final c in argControllers.values) {
        c.dispose();
      }
    }
  }

  String _sanitizeSkillIdentifier(String raw) {
    final cleaned = raw
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return cleaned.isEmpty ? 'param' : cleaned;
  }

  Future<void> _importPromptAsSkill(
    McpServerConfig server,
    McpPromptDescriptor prompt,
  ) async {
    await _skillService.init();
    final skillId = _sanitizeSkillIdentifier(
      'mcp_${server.slug}_${prompt.name}',
    );
    final params = prompt.arguments
        .map(
          (a) => SkillParameter(
            name: _sanitizeSkillIdentifier(a.name),
            description: a.description.isEmpty
                ? 'Argument ${a.name} for ${prompt.name}'
                : a.description,
            type: 'string',
            isRequired: a.required,
          ),
        )
        .toList();

    final argPairs = prompt.arguments
        .map((a) => '${a.name}="{${_sanitizeSkillIdentifier(a.name)}}"')
        .join(', ');
    final stepInstruction =
        'Call ${McpServerService.mcpGetPromptTool} on server_slug="${server.slug}" '
        'with name="${prompt.name}"'
        '${argPairs.isNotEmpty ? ' and arguments {$argPairs}' : ''}, '
        'then execute the returned workflow messages.';

    final skill = CustomSkill(
      id: skillId,
      name: '${server.name}: ${prompt.name}',
      description: prompt.description.isNotEmpty
          ? prompt.description
          : 'Imported MCP prompt "${prompt.name}" from ${server.name}.',
      icon: 'auto_awesome',
      category: 'MCP',
      triggerKeywords: [prompt.name, server.slug],
      parameters: params,
      steps: [
        RecipeStep(
          stepNumber: 1,
          instruction: stepInstruction,
          actionTypeHint: SkillActionTypes.mcpGetPrompt,
          expectedElementHint: jsonEncode({
            'server_slug': server.slug,
            'name': prompt.name,
            'arguments': {
              for (final a in prompt.arguments)
                a.name: '{${_sanitizeSkillIdentifier(a.name)}}',
            },
          }),
        ),
      ],
    );

    await _skillService.saveSkill(skill);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Imported prompt "${prompt.name}" as skill "${skill.name}".'),
      ),
    );
  }

  Widget _buildToolsTab(McpServerConfig server, HubPalette palette) {
    if (server.cachedTools.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'No tools cached yet. Tap Refresh in the toolbar to discover tools from ${server.name}.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: palette.textSecondary),
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(14),
      itemCount: server.cachedTools.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final tool = server.cachedTools[index];
        final isToolEnabled = !server.disabledToolNames.contains(tool.name);
        final effective = server.effectivePolicyFor(tool);
        final exposed = _serverService.exposedNameFor(server, tool.name);
        final hasOverride = server.perToolPolicies.containsKey(tool.name) ||
            server.perToolAllowInBackground.containsKey(tool.name);

        return CompactCard(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tool.name,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: palette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        SelectableText(
                          exposed,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: palette.infoFg,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: isToolEnabled,
                    onChanged: (val) => _serverService.updateToolOverrides(
                      server.id,
                      tool.name,
                      isEnabled: val,
                    ),
                  ),
                ],
              ),
              if (tool.description.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  tool.description,
                  style: TextStyle(fontSize: 12, color: palette.textSecondary),
                ),
              ],
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  if (tool.annotations.readOnlyHint == true)
                    MicroMetaPill(
                      label: 'readOnly',
                      fg: palette.successFg,
                      bg: palette.successBg,
                    ),
                  if (tool.annotations.destructiveHint == true)
                    MicroMetaPill(
                      label: 'destructive',
                      fg: palette.dangerFg,
                      bg: palette.dangerBg,
                    ),
                  if (tool.annotations.openWorldHint == true)
                    MicroMetaPill(
                      label: 'openWorld',
                      fg: palette.warningFg,
                      bg: palette.warningBg,
                    ),
                  if (tool.annotations.idempotentHint == true)
                    MicroMetaPill(
                      label: 'idempotent',
                      fg: palette.tealFg,
                      bg: palette.tealBg,
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<McpInteractivePolicy>(
                      value: effective.interactivePolicy,
                      isExpanded: true,
                      decoration: palette.inputDecoration(
                        labelText: 'Interactive Policy',
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                      ),
                      items: McpInteractivePolicy.values
                          .map(
                            (p) => DropdownMenuItem(
                              value: p,
                              child: Text(
                                p.label,
                                style: const TextStyle(fontSize: 12.5),
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: (val) {
                        if (val != null) {
                          _serverService.updateToolOverrides(
                            server.id,
                            tool.name,
                            interactivePolicy: val,
                          );
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    label: const Text(
                      'Background OK',
                      style: TextStyle(fontSize: 11.5),
                    ),
                    selected: effective.allowInBackground,
                    onSelected: (selected) =>
                        _serverService.updateToolOverrides(
                      server.id,
                      tool.name,
                      allowInBackground: selected,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (hasOverride)
                    TextButton(
                      onPressed: () => _serverService.updateToolOverrides(
                        server.id,
                        tool.name,
                        clearInteractivePolicy: true,
                        clearAllowInBackground: true,
                      ),
                      child: const Text('Reset Default'),
                    ),
                  TextButton.icon(
                    onPressed: server.isEnabled && isToolEnabled
                        ? () => _showToolTestDialog(server, tool)
                        : null,
                    icon: const Icon(Icons.play_arrow_rounded, size: 17),
                    label: const Text('Test Call'),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildResourcesTab(McpServerConfig server, HubPalette palette) {
    if (server.cachedResources.isEmpty &&
        server.cachedResourceTemplates.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'No resources or resource templates cached on ${server.name}.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: palette.textSecondary),
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        for (final r in server.cachedResources) ...[
          CompactCard(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        r.name.isEmpty ? r.uri : r.name,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: palette.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      SelectableText(
                        r.uri,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          color: palette.infoFg,
                        ),
                      ),
                      if (r.description.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          r.description,
                          style: TextStyle(
                            fontSize: 12,
                            color: palette.textSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: server.isEnabled
                      ? () => _readResource(server, initialUri: r.uri)
                      : null,
                  child: const Text('Read'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (server.cachedResourceTemplates.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            'Resource URI Templates',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: palette.textSecondary,
            ),
          ),
          const SizedBox(height: 8),
          for (final t in server.cachedResourceTemplates) ...[
            CompactCard(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t.name.isEmpty ? t.uriTemplate : t.name,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: palette.textPrimary,
                          ),
                        ),
                        SelectableText(
                          t.uriTemplate,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: palette.infoFg,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: server.isEnabled
                        ? () => _readResource(
                              server,
                              initialUri: t.uriTemplate,
                              promptForUri: true,
                            )
                        : null,
                    child: const Text('Read URI...'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ],
    );
  }

  Widget _buildPromptsTab(McpServerConfig server, HubPalette palette) {
    if (server.cachedPrompts.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'No reusable prompts advertised by ${server.name}.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: palette.textSecondary),
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(14),
      itemCount: server.cachedPrompts.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final prompt = server.cachedPrompts[index];
        return CompactCard(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                prompt.name,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                ),
              ),
              if (prompt.description.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  prompt.description,
                  style: TextStyle(fontSize: 12, color: palette.textSecondary),
                ),
              ],
              if (prompt.arguments.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final arg in prompt.arguments)
                      MicroMetaPill(
                        label: arg.required ? '${arg.name}*' : arg.name,
                        fg: palette.accentFg,
                        bg: palette.accentBg,
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  OutlinedButton.icon(
                    onPressed: server.isEnabled
                        ? () => _previewPrompt(server, prompt)
                        : null,
                    icon: const Icon(Icons.visibility_outlined, size: 16),
                    label: const Text('Preview'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: () => _importPromptAsSkill(server, prompt),
                    icon: const Icon(Icons.download_done_rounded, size: 16),
                    label: const Text('Import as Skill'),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = HubPalette.of(context);
    final server = _server;

    if (server == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('MCP Server Inspector')),
        body: const Center(child: Text('MCP server no longer exists.')),
      );
    }

    return DefaultTabController(
      length: 3,
      child: Scaffold(
        backgroundColor: palette.surfaceInset,
        appBar: AppBar(
          title: Text(server.name, style: const TextStyle(fontSize: 17)),
          actions: [
            IconButton(
              tooltip: 'Refresh Capabilities',
              onPressed: _isRefreshing ? null : _refreshCapabilities,
              icon: _isRefreshing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync_rounded),
            ),
          ],
          bottom: TabBar(
            tabs: [
              Tab(text: 'Tools (${server.cachedTools.length})'),
              Tab(
                text: 'Resources (${server.cachedResources.length + server.cachedResourceTemplates.length})',
              ),
              Tab(text: 'Prompts (${server.cachedPrompts.length})'),
            ],
          ),
        ),
        body: Column(
          children: [
            if (server.lastConnectionError != null &&
                server.lastConnectionError!.trim().isNotEmpty)
              Container(
                width: double.infinity,
                color: palette.dangerBg,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                child: Row(
                  children: [
                    Icon(Icons.error_outline_rounded,
                        size: 16, color: palette.dangerFg),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        server.lastConnectionError!,
                        style: TextStyle(fontSize: 12, color: palette.dangerFg),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: TabBarView(
                children: [
                  _buildToolsTab(server, palette),
                  _buildResourcesTab(server, palette),
                  _buildPromptsTab(server, palette),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
