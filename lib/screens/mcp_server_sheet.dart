import 'package:flutter/material.dart';

import '../models/mcp_server.dart';
import '../services/mcp_auth_provider.dart';
import '../services/mcp_client_service.dart';
import '../services/mcp_server_service.dart';
import '../widgets/compact_hub_ui.dart';

class _HeaderRowControllers {
  final TextEditingController name;
  final TextEditingController value;

  _HeaderRowControllers({String initialName = '', String initialValue = ''})
      : name = TextEditingController(text: initialName),
        value = TextEditingController(text: initialValue);

  void dispose() {
    name.dispose();
    value.dispose();
  }
}

/// Adaptive bottom sheet / dialog for adding or editing an [McpServerConfig]
/// and testing connectivity before saving.
class McpServerSheet extends StatefulWidget {
  final McpServerConfig? existingServer;
  final McpServerService? serverService;
  final McpClientService? clientService;

  const McpServerSheet({
    super.key,
    this.existingServer,
    this.serverService,
    this.clientService,
  });

  static Future<McpServerConfig?> show(
    BuildContext context, {
    McpServerConfig? existingServer,
    McpServerService? serverService,
    McpClientService? clientService,
  }) {
    return HubLayout.showAdaptiveSheet<McpServerConfig>(
      context,
      maxWidth: 560,
      builder: (_) => McpServerSheet(
        existingServer: existingServer,
        serverService: serverService,
        clientService: clientService,
      ),
    );
  }

  @override
  State<McpServerSheet> createState() => _McpServerSheetState();
}

class _McpServerSheetState extends State<McpServerSheet> {
  late final McpServerService _serverService;
  late final TextEditingController _nameController;
  late final TextEditingController _urlController;
  late final TextEditingController _bearerController;
  late final TextEditingController _basicUserController;
  late final TextEditingController _basicPassController;
  late final TextEditingController _apiKeyHeaderController;
  late final TextEditingController _apiKeyValueController;
  final List<_HeaderRowControllers> _customHeaderRows = [];

  late McpTransportMode _transport;
  late McpAuthType _authType;
  late McpInteractivePolicy _defaultToolPolicy;
  late bool _isEnabled;
  late bool _exposeGlobally;
  late bool _trustSelfSignedCert;
  bool _obscureSecrets = true;
  bool _hasExistingSecrets = false;
  bool _clearStoredSecrets = false;

  bool _isTesting = false;
  bool _isSaving = false;
  String? _formError;
  McpServerRefreshResult? _testResult;

  bool get _isEditing => widget.existingServer != null;

  @override
  void initState() {
    super.initState();
    _serverService = widget.serverService ?? McpServerService();
    final existing = widget.existingServer;

    _nameController = TextEditingController(text: existing?.name ?? '');
    _urlController = TextEditingController(text: existing?.url ?? '');
    _bearerController = TextEditingController();
    _basicUserController = TextEditingController();
    _basicPassController = TextEditingController();
    _apiKeyHeaderController = TextEditingController(
      text: existing?.apiKeyHeaderName ?? 'X-API-Key',
    );
    _apiKeyValueController = TextEditingController();

    _transport = existing?.transport ?? McpTransportMode.auto;
    _authType = existing?.authType ?? McpAuthType.none;
    _defaultToolPolicy =
        existing?.defaultToolPolicy ?? McpInteractivePolicy.askHuman;
    _isEnabled = existing?.isEnabled ?? true;
    _exposeGlobally = existing?.exposeGlobally ?? false;
    _trustSelfSignedCert = existing?.trustSelfSignedCert ?? false;
    _hasExistingSecrets = existing != null &&
        _serverService.hasStoredSecrets(existing.id) &&
        existing.authType != McpAuthType.none;

    if (existing?.authType == McpAuthType.customHeaders) {
      _customHeaderRows.add(_HeaderRowControllers());
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    _bearerController.dispose();
    _basicUserController.dispose();
    _basicPassController.dispose();
    _apiKeyHeaderController.dispose();
    _apiKeyValueController.dispose();
    for (final row in _customHeaderRows) {
      row.dispose();
    }
    super.dispose();
  }

  String get _previewSlug {
    final existing = widget.existingServer;
    if (existing != null) return existing.slug;
    return _serverService.deriveUniqueSlug(
      _nameController.text.trim().isEmpty ? 'mcp_server' : _nameController.text,
    );
  }

  McpUrlValidationResult get _urlValidation =>
      McpServerConfig.validateUrl(_urlController.text);

  McpServerSecrets? _collectInputSecrets({String? Function(String)? onError}) {
    if (_clearStoredSecrets || _authType == McpAuthType.none) {
      return null;
    }

    switch (_authType) {
      case McpAuthType.none:
        return null;
      case McpAuthType.bearer:
        final token = _bearerController.text.trim();
        if (token.isEmpty) return null;
        final tokenErr = StaticMcpAuthProvider.validateHeaderValue(token);
        if (tokenErr != null) {
          onError?.call(tokenErr);
          return null;
        }
        return McpServerSecrets(bearerToken: token);
      case McpAuthType.basic:
        final user = _basicUserController.text.trim();
        final pass = _basicPassController.text;
        if (user.isEmpty && pass.isEmpty) return null;
        if (user.contains(':')) {
          onError?.call('Basic Auth username cannot contain ":".');
          return null;
        }
        return McpServerSecrets(
          basicUsername: user,
          basicPassword: pass,
        );
      case McpAuthType.apiKey:
        final headerName = _apiKeyHeaderController.text.trim();
        if (headerName.isNotEmpty) {
          final headerErr = StaticMcpAuthProvider.validateHeaderName(headerName);
          if (headerErr != null) {
            onError?.call(headerErr);
            return null;
          }
        }
        final keyVal = _apiKeyValueController.text.trim();
        if (keyVal.isEmpty) return null;
        final valErr = StaticMcpAuthProvider.validateHeaderValue(keyVal);
        if (valErr != null) {
          onError?.call(valErr);
          return null;
        }
        return McpServerSecrets(apiKey: keyVal);
      case McpAuthType.customHeaders:
        final headers = <String, String>{};
        for (final row in _customHeaderRows) {
          final k = row.name.text.trim();
          final v = row.value.text;
          if (k.isEmpty && v.isEmpty) continue;
          final kErr = StaticMcpAuthProvider.validateHeaderName(k);
          if (kErr != null) {
            onError?.call(kErr);
            return null;
          }
          final vErr = StaticMcpAuthProvider.validateHeaderValue(v);
          if (vErr != null) {
            onError?.call(vErr);
            return null;
          }
          headers[k] = v;
        }
        if (headers.isEmpty) return null;
        return McpServerSecrets(customHeaders: headers);
    }
  }

  ({McpServerConfig config, McpServerSecrets? secrets, bool replaceSecrets})?
      _validateAndBuildDraft() {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _formError = 'Server name is required.');
      return null;
    }

    final urlRes = _urlValidation;
    if (!urlRes.isValid) {
      setState(() => _formError = urlRes.error ?? 'Invalid server URL.');
      return null;
    }

    String? apiKeyHeaderName;
    if (_authType == McpAuthType.apiKey) {
      final rawHeader = _apiKeyHeaderController.text.trim();
      apiKeyHeaderName = rawHeader.isEmpty ? 'X-API-Key' : rawHeader;
      final headerErr =
          StaticMcpAuthProvider.validateHeaderName(apiKeyHeaderName);
      if (headerErr != null) {
        setState(() => _formError = headerErr);
        return null;
      }
    }

    String? secretError;
    final inputSecrets = _collectInputSecrets(
      onError: (err) => secretError = err,
    );
    if (secretError != null) {
      setState(() => _formError = secretError);
      return null;
    }

    final existing = widget.existingServer;
    final authChanged = existing != null && existing.authType != _authType;

    // Require secrets for new authenticated servers or cleared secrets, except none.
    final bool hasInputSecrets = inputSecrets != null && !inputSecrets.isEmpty;
    final bool canPreserveOldSecrets = _isEditing &&
        !authChanged &&
        !_clearStoredSecrets &&
        _hasExistingSecrets;

    final bool replaceSecrets = _authType == McpAuthType.none ||
        _clearStoredSecrets ||
        hasInputSecrets ||
        authChanged;

    if (_authType != McpAuthType.none &&
        !hasInputSecrets &&
        !canPreserveOldSecrets) {
      // Allowed (e.g. saving disabled draft), just leave credentials unset unless filled.
    }

    final resolvedId = existing?.id ?? _serverService.generateNewId();
    final draftConfig = (existing ??
            McpServerConfig(
              id: resolvedId,
              name: name,
              slug: _previewSlug,
              url: _urlController.text.trim(),
            ))
        .copyWith(
      id: resolvedId,
      name: name,
      slug: existing?.slug ?? _previewSlug,
      url: _urlController.text.trim(),
      transport: _transport,
      authType: _authType,
      apiKeyHeaderName: _authType == McpAuthType.apiKey ? apiKeyHeaderName : null,
      clearApiKeyHeaderName: _authType != McpAuthType.apiKey,
      exposeGlobally: _exposeGlobally,
      trustSelfSignedCert: _trustSelfSignedCert,
      isEnabled: _isEnabled,
      defaultToolPolicy: _defaultToolPolicy,
    );

    return (
      config: draftConfig,
      secrets: inputSecrets,
      replaceSecrets: replaceSecrets,
    );
  }

  Future<void> _testConnection() async {
    FocusScope.of(context).unfocus();
    setState(() {
      _formError = null;
      _testResult = null;
    });
    final built = _validateAndBuildDraft();
    if (built == null) return;

    setState(() => _isTesting = true);
    try {
      final result = await _serverService.testConnectionDraft(
        built.config,
        draftSecrets: built.secrets,
        useStoredSecretsIfEmpty: _isEditing &&
            !_clearStoredSecrets &&
            built.config.authType == widget.existingServer?.authType,
        client: widget.clientService,
      );
      if (!mounted) return;
      setState(() => _testResult = result);
    } finally {
      if (mounted) {
        setState(() => _isTesting = false);
      }
    }
  }

  Future<void> _save() async {
    FocusScope.of(context).unfocus();
    setState(() => _formError = null);
    final built = _validateAndBuildDraft();
    if (built == null) return;

    setState(() => _isSaving = true);
    try {
      var saved = await _serverService.upsertServer(
        built.config,
        newSecrets: built.secrets,
        replaceSecrets: built.replaceSecrets,
      );
      if (_testResult != null &&
          _testResult!.success &&
          _testResult!.discovery != null) {
        saved = await _serverService.updateServerCapabilities(
              saved.id,
              _testResult!.discovery!,
            ) ??
            saved;
      }
      if (!mounted) return;
      Navigator.of(context).pop(saved);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _formError = McpSecretRedactor.scrubText(e.toString());
        _isSaving = false;
      });
    }
  }

  Widget _buildAuthFields(HubPalette palette) {
    final secretHint = _isEditing && _hasExistingSecrets && !_clearStoredSecrets
        ? 'Leave empty to keep stored credentials'
        : null;

    switch (_authType) {
      case McpAuthType.none:
        return Text(
          'No authentication headers will be sent with MCP requests.',
          style: TextStyle(fontSize: 12, color: palette.textSecondary),
        );
      case McpAuthType.bearer:
        return TextField(
          controller: _bearerController,
          obscureText: _obscureSecrets,
          onChanged: (_) => setState(() => _clearStoredSecrets = false),
          style: TextStyle(fontSize: 13, color: palette.textPrimary),
          decoration: palette.inputDecoration(
            labelText: 'Bearer Token',
            hintText: secretHint ?? 'Enter token (stored locally only)',
            suffixIcon: IconButton(
              icon: Icon(
                _obscureSecrets
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
                size: 18,
              ),
              onPressed: () =>
                  setState(() => _obscureSecrets = !_obscureSecrets),
            ),
          ),
        );
      case McpAuthType.basic:
        return Column(
          children: [
            TextField(
              controller: _basicUserController,
              onChanged: (_) => setState(() => _clearStoredSecrets = false),
              style: TextStyle(fontSize: 13, color: palette.textPrimary),
              decoration: palette.inputDecoration(
                labelText: 'Username',
                hintText: secretHint ?? 'HTTP Basic username',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _basicPassController,
              obscureText: _obscureSecrets,
              onChanged: (_) => setState(() => _clearStoredSecrets = false),
              style: TextStyle(fontSize: 13, color: palette.textPrimary),
              decoration: palette.inputDecoration(
                labelText: 'Password',
                hintText: secretHint ?? 'HTTP Basic password',
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureSecrets
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 18,
                  ),
                  onPressed: () =>
                      setState(() => _obscureSecrets = !_obscureSecrets),
                ),
              ),
            ),
          ],
        );
      case McpAuthType.apiKey:
        return Column(
          children: [
            TextField(
              controller: _apiKeyHeaderController,
              style: TextStyle(fontSize: 13, color: palette.textPrimary),
              decoration: palette.inputDecoration(
                labelText: 'Header Name',
                hintText: 'X-API-Key',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _apiKeyValueController,
              obscureText: _obscureSecrets,
              onChanged: (_) => setState(() => _clearStoredSecrets = false),
              style: TextStyle(fontSize: 13, color: palette.textPrimary),
              decoration: palette.inputDecoration(
                labelText: 'API Key Value',
                hintText: secretHint ?? 'Enter API key value',
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureSecrets
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                    size: 18,
                  ),
                  onPressed: () =>
                      setState(() => _obscureSecrets = !_obscureSecrets),
                ),
              ),
            ),
          ],
        );
      case McpAuthType.customHeaders:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_isEditing && _hasExistingSecrets && !_clearStoredSecrets)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  'Leave all header rows empty to preserve stored headers, or enter a complete replacement set.',
                  style: TextStyle(fontSize: 11.5, color: palette.textSecondary),
                ),
              ),
            for (int i = 0; i < _customHeaderRows.length; i++) ...[
              Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: TextField(
                      controller: _customHeaderRows[i].name,
                      onChanged: (_) =>
                          setState(() => _clearStoredSecrets = false),
                      style: TextStyle(fontSize: 12.5, color: palette.textPrimary),
                      decoration: palette.inputDecoration(
                        labelText: 'Header',
                        hintText: 'X-Tenant-Id',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: _customHeaderRows[i].value,
                      obscureText: _obscureSecrets,
                      onChanged: (_) =>
                          setState(() => _clearStoredSecrets = false),
                      style: TextStyle(fontSize: 12.5, color: palette.textPrimary),
                      decoration: palette.inputDecoration(
                        labelText: 'Value',
                        hintText: 'Secret value',
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.delete_outline_rounded,
                        size: 18, color: palette.dangerFg),
                    tooltip: 'Remove header row',
                    onPressed: () {
                      setState(() {
                        final removed = _customHeaderRows.removeAt(i);
                        removed.dispose();
                      });
                    },
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () {
                  setState(() {
                    _clearStoredSecrets = false;
                    _customHeaderRows.add(_HeaderRowControllers());
                  });
                },
                icon: const Icon(Icons.add_rounded, size: 17),
                label: const Text('Add Header'),
              ),
            ),
          ],
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = HubPalette.of(context);
    final urlRes = _urlValidation;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 14, 16, 16 + bottomInset),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _isEditing ? 'Edit MCP Server' : 'Add MCP Server',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _nameController,
                onChanged: (_) => setState(() {}),
                style: TextStyle(fontSize: 13.5, color: palette.textPrimary),
                decoration: palette.inputDecoration(
                  labelText: 'Server Name',
                  hintText: 'e.g., Home Assistant or Linear Workspace',
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  MicroMetaPill(
                    label: 'slug: $_previewSlug',
                    icon: Icons.tag_rounded,
                    fg: palette.infoFg,
                    bg: palette.infoBg,
                  ),
                  if (_isEditing) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Immutable so existing skill/persona links stay valid.',
                        style: TextStyle(
                          fontSize: 11,
                          color: palette.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _urlController,
                onChanged: (_) => setState(() {}),
                keyboardType: TextInputType.url,
                style: TextStyle(fontSize: 13, color: palette.textPrimary),
                decoration: palette.inputDecoration(
                  labelText: 'Endpoint URL',
                  hintText: 'https://mcp.example.com/mcp or http://192.168.1.50:8080/mcp',
                  errorText:
                      _urlController.text.trim().isNotEmpty && !urlRes.isValid
                          ? urlRes.error
                          : null,
                ),
              ),
              if (urlRes.isValid && urlRes.isLocalHttp) ...[
                const SizedBox(height: 8),
                CompactCard(
                  backgroundColor: palette.warningBg,
                  borderColor: palette.warningFg.withValues(alpha: 0.45),
                  padding: const EdgeInsets.all(10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.warning_amber_rounded,
                          size: 18, color: palette.warningFg),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Plaintext HTTP detected for private LAN / Tailscale host. Credentials and tool payloads are unencrypted on this network.',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: palette.warningFg,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<McpTransportMode>(
                      value: _transport,
                      isExpanded: true,
                      decoration: palette.inputDecoration(labelText: 'Transport'),
                      items: McpTransportMode.values
                          .map(
                            (m) => DropdownMenuItem(
                              value: m,
                              child: Text(
                                m.label,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: (val) {
                        if (val != null) setState(() => _transport = val);
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: DropdownButtonFormField<McpInteractivePolicy>(
                      value: _defaultToolPolicy,
                      isExpanded: true,
                      decoration: palette.inputDecoration(
                        labelText: 'Default Tool Policy',
                      ),
                      items: McpInteractivePolicy.values
                          .map(
                            (p) => DropdownMenuItem(
                              value: p,
                              child: Text(
                                p.label,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: (val) {
                        if (val != null) {
                          setState(() => _defaultToolPolicy = val);
                        }
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<McpAuthType>(
                value: _authType,
                isExpanded: true,
                decoration: palette.inputDecoration(labelText: 'Authentication'),
                items: McpAuthType.values
                    .map(
                      (a) => DropdownMenuItem(
                        value: a,
                        child: Text(a.label, style: const TextStyle(fontSize: 13)),
                      ),
                    )
                    .toList(),
                onChanged: (val) {
                  if (val == null) return;
                  setState(() {
                    _authType = val;
                    _clearStoredSecrets = false;
                    if (val == McpAuthType.customHeaders &&
                        _customHeaderRows.isEmpty) {
                      _customHeaderRows.add(_HeaderRowControllers());
                    }
                  });
                },
              ),
              const SizedBox(height: 10),
              CompactCard(
                backgroundColor: palette.surfaceInset,
                padding: const EdgeInsets.all(10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildAuthFields(palette),
                    if (_isEditing &&
                        _hasExistingSecrets &&
                        _authType != McpAuthType.none) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _clearStoredSecrets
                                  ? 'Stored credentials will be removed on Save.'
                                  : 'Stored credentials are isolated in local mcp_secrets.json (never exported).',
                              style: TextStyle(
                                fontSize: 11,
                                color: _clearStoredSecrets
                                    ? palette.dangerFg
                                    : palette.textSecondary,
                              ),
                            ),
                          ),
                          TextButton(
                            onPressed: () {
                              setState(() {
                                _clearStoredSecrets = !_clearStoredSecrets;
                                _bearerController.clear();
                                _basicUserController.clear();
                                _basicPassController.clear();
                                _apiKeyValueController.clear();
                                for (final row in _customHeaderRows) {
                                  row.value.clear();
                                }
                              });
                            },
                            child: Text(
                              _clearStoredSecrets ? 'Undo Clear' : 'Clear Secrets',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: _clearStoredSecrets
                                    ? palette.accentFg
                                    : palette.dangerFg,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text('Enable Server', style: TextStyle(fontSize: 13.5)),
                subtitle: const Text(
                  'Disabled servers are hidden from tool prompts and fail-closed at runtime.',
                  style: TextStyle(fontSize: 11.5),
                ),
                value: _isEnabled,
                onChanged: (v) => setState(() => _isEnabled = v),
              ),
              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'Expose to Inherit-Global Personas',
                  style: TextStyle(fontSize: 13.5),
                ),
                subtitle: const Text(
                  'When off, only Personas with Custom MCP Scope selecting this server can access its tools.',
                  style: TextStyle(fontSize: 11.5),
                ),
                value: _exposeGlobally,
                onChanged: (v) => setState(() => _exposeGlobally = v),
              ),
              if (urlRes.uri == null || urlRes.uri!.scheme == 'https')
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Trust Self-Signed Certificate',
                    style: TextStyle(fontSize: 13.5),
                  ),
                  subtitle: const Text(
                    'Applies only to this server host and port for local/private HTTPS deployments.',
                    style: TextStyle(fontSize: 11.5),
                  ),
                  value: _trustSelfSignedCert,
                  onChanged: (v) => setState(() => _trustSelfSignedCert = v),
                ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _isTesting ? null : _testConnection,
                  icon: _isTesting
                      ? const SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.sync_rounded, size: 18),
                  label: Text(
                    _isTesting
                        ? 'Testing & Discovering...'
                        : 'Test Connection & Refresh Capabilities',
                  ),
                ),
              ),
              if (_testResult != null) ...[
                const SizedBox(height: 8),
                CompactCard(
                  backgroundColor: _testResult!.success
                      ? palette.successBg
                      : palette.dangerBg,
                  borderColor: (_testResult!.success
                          ? palette.successFg
                          : palette.dangerFg)
                      .withValues(alpha: 0.45),
                  padding: const EdgeInsets.all(10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        _testResult!.success
                            ? Icons.check_circle_outline_rounded
                            : Icons.error_outline_rounded,
                        size: 18,
                        color: _testResult!.success
                            ? palette.successFg
                            : palette.dangerFg,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _testResult!.success
                              ? 'Connected (${_testResult!.discovery?.detectedTransport.label ?? 'MCP'}): '
                                  '${_testResult!.discovery?.tools.length ?? 0} tools, '
                                  '${_testResult!.discovery?.resources.length ?? 0} resources, '
                                  '${_testResult!.discovery?.prompts.length ?? 0} prompts discovered.'
                              : (_testResult!.errorMessage ?? 'Connection failed.'),
                          style: TextStyle(
                            fontSize: 12,
                            color: _testResult!.success
                                ? palette.successFg
                                : palette.dangerFg,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (_formError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _formError!,
                  style: TextStyle(fontSize: 12, color: palette.dangerFg),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _isSaving ? null : _save,
                    icon: _isSaving
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.save_rounded, size: 18),
                    label: Text(_isEditing ? 'Save Changes' : 'Add Server'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
