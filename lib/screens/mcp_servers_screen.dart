import 'package:flutter/material.dart';

import '../models/mcp_server.dart';
import '../services/custom_skill_service.dart';
import '../services/mcp_client_service.dart';
import '../services/mcp_server_service.dart';
import '../widgets/compact_hub_ui.dart';
import 'mcp_server_inspector_screen.dart';
import 'mcp_server_sheet.dart';

/// Management screen for global MCP feature flags and configured MCP servers.
class McpServersScreen extends StatefulWidget {
  final McpServerService? serverService;
  final McpClientService? clientService;
  final CustomSkillService? skillService;

  const McpServersScreen({
    super.key,
    this.serverService,
    this.clientService,
    this.skillService,
  });

  @override
  State<McpServersScreen> createState() => _McpServersScreenState();
}

class _McpServersScreenState extends State<McpServersScreen> {
  late final McpServerService _serverService;
  late final McpClientService _clientService;
  late final CustomSkillService _skillService;
  final Set<String> _refreshingServerIds = {};
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _serverService = widget.serverService ?? McpServerService();
    _clientService = widget.clientService ??
        McpClientService(authProvider: _serverService.createAuthProvider());
    _skillService = widget.skillService ?? CustomSkillService();
    _serverService.settingsChangedNotifier.addListener(_onChanged);
    _initServices();
  }

  Future<void> _initServices() async {
    await _serverService.init();
    if (mounted) {
      setState(() => _loaded = true);
    }
  }

  @override
  void dispose() {
    _serverService.settingsChangedNotifier.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _openServerSheet([McpServerConfig? existing]) async {
    await McpServerSheet.show(
      context,
      existingServer: existing,
      serverService: _serverService,
      clientService: _clientService,
    );
  }

  Future<void> _refreshServer(McpServerConfig server) async {
    if (_refreshingServerIds.contains(server.id)) return;
    setState(() => _refreshingServerIds.add(server.id));
    try {
      final res = await _serverService.refreshServer(
        server.id,
        client: _clientService,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            res.success
                ? '${server.name}: ${res.discovery?.tools.length ?? 0} tools, '
                    '${res.discovery?.resources.length ?? 0} resources, '
                    '${res.discovery?.prompts.length ?? 0} prompts.'
                : '${server.name}: ${res.errorMessage ?? 'Connection failed.'}',
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _refreshingServerIds.remove(server.id));
      }
    }
  }

  Future<void> _confirmDelete(McpServerConfig server) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete MCP Server?'),
        content: Text(
          'Remove "${server.name}" (${server.slug}) and its locally stored credentials? '
          'Any skills referencing mcp__${server.slug}__* will stop resolving until another server provides them.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _serverService.deleteServer(server.id);
    }
  }

  ({Color fg, Color bg, IconData icon}) _statusStyle(
    McpServerStatus status,
    HubPalette palette,
  ) {
    switch (status) {
      case McpServerStatus.connected:
        return (
          fg: palette.successFg,
          bg: palette.successBg,
          icon: Icons.check_circle_outline_rounded,
        );
      case McpServerStatus.authError:
        return (
          fg: palette.dangerFg,
          bg: palette.dangerBg,
          icon: Icons.lock_outline_rounded,
        );
      case McpServerStatus.unreachable:
        return (
          fg: palette.warningFg,
          bg: palette.warningBg,
          icon: Icons.cloud_off_rounded,
        );
      case McpServerStatus.disabled:
        return (
          fg: palette.textSecondary,
          bg: palette.surfaceInset,
          icon: Icons.pause_circle_outline_rounded,
        );
      case McpServerStatus.idleCached:
        return (
          fg: palette.infoFg,
          bg: palette.infoBg,
          icon: Icons.hub_outlined,
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = HubPalette.of(context);
    final servers = _serverService.servers;

    return Scaffold(
      backgroundColor: palette.surfaceInset,
      appBar: AppBar(
        toolbarHeight: 50,
        centerTitle: false,
        title: Text(
          'MCP Servers',
          style: TextStyle(
            fontWeight: FontWeight.w700,
            fontSize: 16.5,
            color: palette.textPrimary,
          ),
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          AppBarActionPill(
            icon: Icons.add_rounded,
            label: 'New',
            tooltip: 'Add MCP server',
            onPressed: () => _openServerSheet(),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 24),
              children: [
                CompactSectionCard(
                  title: 'Global MCP Controls',
                  icon: Icons.tune_rounded,
                  summary:
                      _serverService.mcpEnabled ? 'Enabled' : 'Disabled (Default)',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          'Enable MCP Client',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle: const Text(
                          'Master kill-switch. Off by default; cancels active calls immediately when disabled.',
                          style: TextStyle(fontSize: 11.5),
                        ),
                        value: _serverService.mcpEnabled,
                        onChanged: (val) => _serverService.setMcpEnabled(val),
                      ),
                      const Divider(height: 12),
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: const Text(
                          'Allow MCP in Background Routines',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle: const Text(
                          'Also requires per-tool "Background OK" and auto-allow safety policy (Ask Human always fails closed).',
                          style: TextStyle(fontSize: 11.5),
                        ),
                        value: _serverService.allowMcpInBackground,
                        onChanged: (val) =>
                            _serverService.setAllowMcpInBackground(val),
                      ),
                      const Divider(height: 12),
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Per-Prompt MCP Tool Cap',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          MicroMetaPill(
                            label: '${_serverService.promptToolCap} tools',
                            fg: palette.infoFg,
                            bg: palette.infoBg,
                          ),
                        ],
                      ),
                      Slider(
                        value: _serverService.promptToolCap.toDouble(),
                        min: McpServerService.minPromptToolCap.toDouble(),
                        max: McpServerService.maxPromptToolCap.toDouble(),
                        divisions: McpServerService.maxPromptToolCap -
                            McpServerService.minPromptToolCap,
                        label: '${_serverService.promptToolCap}',
                        onChanged: (val) =>
                            _serverService.setPromptToolCap(val.round()),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Configured Servers (${servers.length})',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: palette.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (servers.isEmpty)
                  CompactCard(
                    padding: const EdgeInsets.all(18),
                    child: Column(
                      children: [
                        Icon(
                          Icons.hub_outlined,
                          size: 36,
                          color: palette.textSecondary,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'No MCP servers configured yet',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: palette.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Connect remote HTTPS MCP endpoints or LAN/Tailscale MCP bridges to expose dynamic tools, resources, and prompt templates.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: palette.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: palette.filledPrimaryBg,
                            foregroundColor: palette.filledPrimaryFg,
                          ),
                          onPressed: () => _openServerSheet(),
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: const Text('Add MCP Server'),
                        ),
                      ],
                    ),
                  )
                else
                  for (final server in servers) ...[
                    _buildServerCard(server, palette),
                    const SizedBox(height: 10),
                  ],
              ],
            ),
    );
  }

  Widget _buildServerCard(McpServerConfig server, HubPalette palette) {
    final status = server.computeStatus();
    final stStyle = _statusStyle(status, palette);
    final isRefreshing = _refreshingServerIds.contains(server.id);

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
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            server.name,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w700,
                              color: palette.textPrimary,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 6),
                        MicroMetaPill(
                          label: server.slug,
                          fg: palette.textSecondary,
                          bg: palette.surfaceInset,
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      server.url,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: palette.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                value: server.isEnabled,
                onChanged: (val) =>
                    _serverService.setServerEnabled(server.id, val),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              MicroMetaPill(
                label: status.label,
                icon: stStyle.icon,
                fg: stStyle.fg,
                bg: stStyle.bg,
              ),
              MicroMetaPill(
                label: server.transport.label,
                fg: palette.infoFg,
                bg: palette.infoBg,
              ),
              MicroMetaPill(
                label: server.authType.label,
                fg: palette.accentFg,
                bg: palette.accentBg,
              ),
              if (server.exposeGlobally)
                MicroMetaPill(
                  label: 'Global',
                  fg: palette.tealFg,
                  bg: palette.tealBg,
                ),
              if (server.isInsecureLocalHttp)
                MicroMetaPill(
                  label: 'LAN HTTP',
                  icon: Icons.warning_amber_rounded,
                  fg: palette.warningFg,
                  bg: palette.warningBg,
                )
              else if (server.trustSelfSignedCert)
                MicroMetaPill(
                  label: 'Self-Signed TLS',
                  icon: Icons.verified_user_outlined,
                  fg: palette.warningFg,
                  bg: palette.warningBg,
                ),
              MicroMetaPill(
                label:
                    'T:${server.cachedTools.length} · R:${server.cachedResources.length} · P:${server.cachedPrompts.length}',
                fg: palette.textSecondary,
                bg: palette.surfaceInset,
              ),
            ],
          ),
          if (server.lastConnectionError != null &&
              server.lastConnectionError!.trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: palette.dangerBg,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                server.lastConnectionError!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.5, color: palette.dangerFg),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 4,
            children: [
              TextButton.icon(
                onPressed: isRefreshing ? null : () => _refreshServer(server),
                icon: isRefreshing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync_rounded, size: 16),
                label: Text(isRefreshing ? 'Refreshing...' : 'Refresh'),
              ),
              TextButton.icon(
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => McpServerInspectorScreen(
                        serverId: server.id,
                        serverService: _serverService,
                        clientService: _clientService,
                        skillService: _skillService,
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.tune_rounded, size: 16),
                label: const Text('Inspect'),
              ),
              TextButton.icon(
                onPressed: () => _openServerSheet(server),
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: const Text('Edit'),
              ),
              TextButton.icon(
                onPressed: () => _confirmDelete(server),
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 16,
                  color: palette.dangerFg,
                ),
                label: Text(
                  'Delete',
                  style: TextStyle(color: palette.dangerFg),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
