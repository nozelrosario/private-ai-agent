import 'dart:convert';
import 'package:flutter/material.dart';
import '../models/agent_persona.dart';
import '../models/custom_skill.dart';
import '../models/golden_test.dart';
import '../models/hitl_request.dart';
import '../services/ai_service.dart';
import '../services/app_launcher_service.dart';
import '../services/custom_skill_service.dart';
import '../services/evaluation_service.dart';
import '../services/golden_test_service.dart';
import '../services/in_app_hitl_service.dart';
import '../services/persona_service.dart';
import '../services/screen_automation_service.dart';
import '../services/shizuku_service.dart';
import '../services/task_executor.dart';
import 'persona_editor_screen.dart';
import 'skill_editor_screen.dart';

class EvaluationWorkbenchScreen extends StatefulWidget {
  final AiService aiService;
  final CustomSkill? candidateSkill;
  final CustomSkill? originalSkill;
  final AgentPersona? candidatePersona;
  final AgentPersona? originalPersona;
  final List<CustomSkill> proposedNewSkills;
  final String? rationale;
  final List<String> suggestedTestPrompts;

  const EvaluationWorkbenchScreen({
    super.key,
    required this.aiService,
    this.candidateSkill,
    this.originalSkill,
    this.candidatePersona,
    this.originalPersona,
    this.proposedNewSkills = const [],
    this.rationale,
    this.suggestedTestPrompts = const [],
  }) : assert(candidateSkill != null || candidatePersona != null);

  @override
  State<EvaluationWorkbenchScreen> createState() =>
      _EvaluationWorkbenchScreenState();
}

class _EvaluationWorkbenchScreenState extends State<EvaluationWorkbenchScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  late final EvaluationService _evaluationService;
  final CustomSkillService _skillService = CustomSkillService();
  final PersonaService _personaService = PersonaService();
  final ScreenAutomationService _screenService = ScreenAutomationService();

  final TextEditingController _dryRunPromptCtrl = TextEditingController();
  final TextEditingController _sandboxPromptCtrl = TextEditingController();
  final Map<String, TextEditingController> _paramCtrls = {};

  bool _isDryRunning = false;
  SkillDryRunComparison? _skillDryRun;
  PersonaDryRunComparison? _personaDryRun;

  bool _isSandboxRunning = false;
  TaskExecutor? _activeExecutor;
  final List<String> _sandboxLogs = [];
  String? _sandboxOutcome;

  final GoldenTestService _goldenService = GoldenTestService();
  List<GoldenTestCase> _goldenCases = const [];
  bool _includeLlmRegression = false;
  bool _isRegressionRunning = false;
  CancellationToken? _regressionCancelToken;
  GoldenSuiteRunResult? _regressionRun;

  bool get _isSkill => widget.candidateSkill != null;
  bool get _isDraftOfExisting => _isSkill
      ? widget.candidateSkill!.isDraft
      : widget.candidatePersona!.isDraft;

  GoldenTargetType get _targetType =>
      _isSkill ? GoldenTargetType.skill : GoldenTargetType.persona;

  String get _resolvedTargetId => GoldenTestService.resolveTargetId(
        originalId:
            _isSkill ? widget.originalSkill?.id : widget.originalPersona?.id,
        draftOfId: _isSkill
            ? widget.candidateSkill!.draftOfSkillId
            : widget.candidatePersona!.draftOfPersonaId,
        candidateId:
            _isSkill ? widget.candidateSkill!.id : widget.candidatePersona!.id,
      );

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 4, vsync: this);
    _evaluationService = EvaluationService(widget.aiService);
    _goldenService.casesChangedNotifier.addListener(_onGoldenCasesChanged);
    _goldenCases = _goldenService.getCasesForTarget(_targetType, _resolvedTargetId);
    _goldenService.init().then((_) {
      if (mounted) _refreshGoldenCases();
    });

    final defaultPrompt = widget.suggestedTestPrompts.isNotEmpty
        ? widget.suggestedTestPrompts.first
        : (_isSkill
            ? 'Run ${widget.candidateSkill!.name}'
            : 'Test ${widget.candidatePersona!.name}');
    _dryRunPromptCtrl.text = defaultPrompt;
    _sandboxPromptCtrl.text = defaultPrompt;

    if (_isSkill) {
      for (final param in widget.candidateSkill!.parameters) {
        _paramCtrls[param.name] =
            TextEditingController(text: param.defaultValue ?? '');
      }
    }
  }

  @override
  void dispose() {
    _goldenService.casesChangedNotifier.removeListener(_onGoldenCasesChanged);
    _regressionCancelToken?.cancel();
    _tabController.dispose();
    _dryRunPromptCtrl.dispose();
    _sandboxPromptCtrl.dispose();
    for (final c in _paramCtrls.values) {
      c.dispose();
    }
    _activeExecutor?.cancel();
    super.dispose();
  }

  void _onGoldenCasesChanged() {
    if (!mounted) return;
    _refreshGoldenCases();
  }

  void _refreshGoldenCases() {
    setState(() {
      _goldenCases =
          _goldenService.getCasesForTarget(_targetType, _resolvedTargetId);
    });
  }

  Future<void> _runDryRun() async {
    final prompt = _dryRunPromptCtrl.text.trim();
    if (prompt.isEmpty) return;

    setState(() => _isDryRunning = true);
    try {
      if (_isSkill) {
        final manualParams = <String, String>{};
        _paramCtrls.forEach((k, ctrl) {
          if (ctrl.text.trim().isNotEmpty) {
            manualParams[k] = ctrl.text.trim();
          }
        });
        final res = await _evaluationService.simulateSkillDryRun(
          testPrompt: prompt,
          candidate: widget.candidateSkill!,
          original: widget.originalSkill,
          manualFallbackParams: manualParams,
        );
        if (mounted) setState(() => _skillDryRun = res);
      } else {
        final res = await _evaluationService.simulatePersonaDryRun(
          testPrompt: prompt,
          candidate: widget.candidatePersona!,
          original: widget.originalPersona,
          extraSkills: widget.proposedNewSkills,
        );
        if (mounted) setState(() => _personaDryRun = res);
      }
    } finally {
      if (mounted) setState(() => _isDryRunning = false);
    }
  }

  Future<void> _runLiveSandbox() async {
    final prompt = _sandboxPromptCtrl.text.trim();
    if (prompt.isEmpty) return;

    final serviceRunning = await _screenService.isServiceRunning();
    if (!serviceRunning) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Enable PrivateAgent Screen Control in Android Accessibility Settings to run live tests.',
          ),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    setState(() {
      _isSandboxRunning = true;
      _sandboxLogs.clear();
      _sandboxOutcome = null;
    });

    final executor = TaskExecutor(
      aiService: widget.aiService,
      screenService: _screenService,
      appLauncher: AppLauncherService(),
      shizukuService: ShizukuService(),
      onProgress: (msg) {
        if (mounted) {
          setState(() => _sandboxLogs.add(msg));
        }
      },
      onConfirmationRequired: (confirmPrompt) async {
        if (!mounted) return false;
        final res = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.shield_rounded, color: Colors.amber),
                SizedBox(width: 8),
                Text('Sandbox Checkpoint'),
              ],
            ),
            content: Text(confirmPrompt),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Deny / Stop'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Allow Step'),
              ),
            ],
          ),
        );
        return res ?? false;
      },
      onNotifyHuman: (notification) async {
        if (mounted) {
          setState(() => _sandboxLogs.add('[NOTIFY] ${notification.message}'));
        }
        return true;
      },
      onHumanInputRequired: (request) async {
        if (InAppHitlService().navigatorKey.currentContext != null) {
          return await InAppHitlService().requestHumanInput(
            request,
            bringToForeground: true,
          );
        }
        if (!mounted) {
          return HumanInputResponse.cancelled(channel: 'sandbox');
        }
        final controller = TextEditingController();
        try {
          final resp = await showDialog<HumanInputResponse>(
            context: context,
            barrierDismissible: false,
            builder: (ctx) => AlertDialog(
              title: Text(
                request.inputType == HumanInputType.confirm
                    ? 'Sandbox Confirmation'
                    : 'Sandbox Input Needed',
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(request.question),
                  if (request.inputType == HumanInputType.choice &&
                      request.options.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: request.options
                          .map(
                            (opt) => FilledButton.tonal(
                              onPressed: () => Navigator.pop(
                                ctx,
                                HumanInputResponse.answeredValue(
                                  opt,
                                  channel: 'sandbox',
                                ),
                              ),
                              child: Text(opt),
                            ),
                          )
                          .toList(),
                    ),
                  ],
                  if (request.inputType == HumanInputType.text) ...[
                    const SizedBox(height: 12),
                    TextField(
                      controller: controller,
                      obscureText: request.sensitive,
                      decoration: const InputDecoration(
                        hintText: 'Enter response...',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(
                    ctx,
                    HumanInputResponse.cancelled(channel: 'sandbox'),
                  ),
                  child: const Text('Cancel'),
                ),
                if (request.inputType == HumanInputType.confirm) ...[
                  TextButton(
                    onPressed: () => Navigator.pop(
                      ctx,
                      HumanInputResponse.approvedChoice(
                        approved: false,
                        channel: 'sandbox',
                      ),
                    ),
                    child: const Text('Reject'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(
                      ctx,
                      HumanInputResponse.approvedChoice(
                        approved: true,
                        channel: 'sandbox',
                      ),
                    ),
                    child: const Text('Approve'),
                  ),
                ],
                if (request.inputType == HumanInputType.text)
                  FilledButton(
                    onPressed: () => Navigator.pop(
                      ctx,
                      HumanInputResponse.answeredValue(
                        controller.text.trim(),
                        channel: 'sandbox',
                      ),
                    ),
                    child: const Text('Submit'),
                  ),
              ],
            ),
          );
          return resp ?? HumanInputResponse.cancelled(channel: 'sandbox');
        } finally {
          controller.dispose();
        }
      },
      hitlChannelLabel: 'Sandbox',
    );

    _activeExecutor = executor;

    try {
      final sandboxParams = <String, String>{};
      _paramCtrls.forEach((k, c) {
        if (c.text.trim().isNotEmpty) {
          sandboxParams[k] = c.text.trim();
        }
      });

      final outcome = await executor.executeTask(
        prompt,
        sandboxSkill: widget.candidateSkill,
        sandboxPersona: widget.candidatePersona,
        sandboxParameters: sandboxParams.isNotEmpty ? sandboxParams : null,
      );
      if (mounted) setState(() => _sandboxOutcome = outcome);
    } catch (e) {
      if (mounted) setState(() => _sandboxOutcome = 'Error: $e');
    } finally {
      _activeExecutor = null;
      if (mounted) setState(() => _isSandboxRunning = false);
    }
  }

  Future<void> _promoteOrSave() async {
    await _goldenService.init();
    final currentCases =
        _goldenService.getCasesForTarget(_targetType, _resolvedTargetId);
    if (currentCases.isNotEmpty) {
      final offlineCheck = _evaluationService.runOfflineDeterministicSuite(
        targetType: _targetType,
        candidate:
            _isSkill ? widget.candidateSkill! : widget.candidatePersona!,
        original:
            _isSkill ? widget.originalSkill : widget.originalPersona,
        cases: currentCases,
      );
      if (mounted) {
        setState(() {
          _goldenCases = currentCases;
          _regressionRun ??= offlineCheck;
        });
      }
      final blockingResults = <GoldenCaseResult>[
        ...offlineCheck.caseResults.where((r) =>
            r.verdict == GoldenCaseVerdict.regressed ||
            (!offlineCheck.hasOriginalBaseline &&
                r.verdict == GoldenCaseVerdict.failed)),
        if (_regressionRun != null && _regressionRun != offlineCheck)
          ..._regressionRun!.caseResults.where((r) =>
              (r.verdict == GoldenCaseVerdict.regressed ||
                  (!_regressionRun!.hasOriginalBaseline &&
                      r.verdict == GoldenCaseVerdict.failed)) &&
              offlineCheck.caseResults.every(
                  (o) => o.testCase.id != r.testCase.id || o.candidatePassed)),
      ];

      if (blockingResults.isNotEmpty) {
        if (!mounted) return;
        final proceed = await showDialog<bool>(
          context: context,
          builder: (dialogCtx) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Colors.orange),
                SizedBox(width: 8),
                Expanded(child: Text('Regression Warning')),
              ],
            ),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${blockingResults.length} golden test case(s) flagged a failure or regression against "$_resolvedTargetId":',
                      style: const TextStyle(fontSize: 13),
                    ),
                    const SizedBox(height: 10),
                    ...blockingResults.map((r) => Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '• ${r.testCase.name} (${r.verdict.name.toUpperCase()})',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 12,
                                ),
                              ),
                              if (r.offlineFailures.isNotEmpty)
                                Text(
                                  r.offlineFailures.join(' '),
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    color: Colors.redAccent,
                                  ),
                                ),
                            ],
                          ),
                        )),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogCtx, true),
                child: const Text('Save Anyway'),
              ),
            ],
          ),
        );
        if (proceed != true) return;
      }
    }

    if (_isSkill) {
      final candidate = widget.candidateSkill!;
      if (_isDraftOfExisting) {
        await _skillService.promoteDraft(candidate.id);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                  'Switched "${candidate.name}" to the new version (one-step rollback available).'),
              backgroundColor: Colors.green,
            ),
          );
          Navigator.pop(context, true);
        }
      } else {
        await _skillService.saveSkill(candidate);
        if (candidate.isEnabled) {
          await _personaService.assignSkillToDefaultAndMatchingPersonas(
            candidate.id,
            category: candidate.category,
          );
        }
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Saved skill "${candidate.name}"!')),
          );
          Navigator.pop(context, true);
        }
      }
    } else {
      final candidate = widget.candidatePersona!;
      for (final newSkill in widget.proposedNewSkills) {
        await _skillService.saveSkill(newSkill);
      }
      if (_isDraftOfExisting) {
        await _personaService.promoteDraft(candidate.id);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                  'Switched "${candidate.name}" to the new version (one-step rollback available).'),
              backgroundColor: Colors.green,
            ),
          );
          Navigator.pop(context, true);
        }
      } else {
        await _personaService.savePersona(candidate);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Saved persona "${candidate.name}"!')),
          );
          Navigator.pop(context, true);
        }
      }
    }
  }

  Future<void> _saveAsSeparateCopy() async {
    if (_isSkill) {
      final created = await _skillService.promoteDraftAsNew(
        widget.candidateSkill!.id,
      );
      final savedSkill = created ??
          widget.candidateSkill!.copyWith(
            id: 'skill_${DateTime.now().millisecondsSinceEpoch}',
            clearDraftOfSkillId: true,
          );
      if (created == null) {
        await _skillService.saveSkill(savedSkill);
      }
      if (savedSkill.isEnabled) {
        await _personaService.assignSkillToDefaultAndMatchingPersonas(
          savedSkill.id,
          category: savedSkill.category,
        );
      }
    } else {
      for (final newSkill in widget.proposedNewSkills) {
        await _skillService.saveSkill(newSkill);
      }
      final created = await _personaService.promoteDraftAsNew(
        widget.candidatePersona!.id,
      );
      if (created == null) {
        await _personaService.savePersona(
          widget.candidatePersona!.copyWith(
            id: 'persona_${DateTime.now().millisecondsSinceEpoch}',
            clearDraftOfPersonaId: true,
          ),
        );
      }
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Saved as a separate library entry.')),
      );
      Navigator.pop(context, true);
    }
  }

  Future<void> _discard() async {
    if (_isDraftOfExisting) {
      if (_isSkill) {
        await _skillService.discardDraft(widget.candidateSkill!.id);
      } else {
        await _personaService.discardDraft(widget.candidatePersona!.id);
      }
    }
    if (mounted) Navigator.pop(context, false);
  }

  Future<void> _openEditor() async {
    if (mounted) {
      setState(() => _regressionRun = null);
    }
    if (_isSkill) {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SkillEditorScreen(
            skillToEdit: widget.candidateSkill,
            aiService: widget.aiService,
          ),
        ),
      );
    } else {
      for (final newSkill in widget.proposedNewSkills) {
        await _skillService.saveSkill(newSkill);
      }
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PersonaEditorScreen(
            personaToEdit: widget.candidatePersona,
            aiService: widget.aiService,
          ),
        ),
      );
    }
    if (mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = _isSkill
        ? widget.candidateSkill!.name
        : widget.candidatePersona!.name;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          children: [
            const Text('Evaluation Workbench',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17)),
            Text(
              name,
              style: const TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ],
        ),
        bottom: TabBar(
          controller: _tabController,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: const [
            Tab(icon: Icon(Icons.compare_arrows_rounded), text: 'Diff & Audit'),
            Tab(icon: Icon(Icons.science_outlined), text: 'Dry-Run'),
            Tab(icon: Icon(Icons.fact_check_outlined), text: 'Regression'),
            Tab(icon: Icon(Icons.play_circle_outline), text: 'Live Test'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildDiffTab(theme),
          _buildDryRunTab(theme),
          _buildRegressionTab(theme),
          _buildLiveSandboxTab(theme),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            border: Border(top: BorderSide(color: Colors.grey.withOpacity(0.2))),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _isSandboxRunning ? null : _promoteOrSave,
                      icon: Icon(_isDraftOfExisting
                          ? Icons.swap_horiz_rounded
                          : Icons.save_rounded),
                      label: Text(_isDraftOfExisting
                          ? 'Switch to New Version'
                          : 'Save to Library'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                alignment: WrapAlignment.spaceEvenly,
                spacing: 4,
                runSpacing: 4,
                children: [
                  TextButton.icon(
                    onPressed: _isSandboxRunning ? null : _openEditor,
                    icon: const Icon(Icons.edit_outlined, size: 16),
                    label: const Text('Edit'),
                  ),
                  TextButton.icon(
                    onPressed: _isSandboxRunning ? null : _saveAsSeparateCopy,
                    icon: const Icon(Icons.copy_all_rounded, size: 16),
                    label: const Text('Save as Copy'),
                  ),
                  TextButton.icon(
                    onPressed: _isSandboxRunning ? null : _discard,
                    icon: const Icon(Icons.delete_outline_rounded,
                        size: 16, color: Colors.redAccent),
                    label: const Text('Discard',
                        style: TextStyle(color: Colors.redAccent)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDiffTab(ThemeData theme) {
    final diff = _isSkill
        ? _evaluationService.computeSkillDiff(
            widget.originalSkill,
            widget.candidateSkill!,
          )
        : _evaluationService.computePersonaDiff(
            widget.originalPersona,
            widget.candidatePersona!,
            availableSkills: [
              ..._skillService.getAllSkills(includeDisabled: true),
              ...widget.proposedNewSkills,
            ],
          );

    final rationale = widget.rationale ??
        (_isSkill
            ? widget.candidateSkill!.enhancementRationale
            : widget.candidatePersona!.enhancementRationale);

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (rationale != null && rationale.trim().isNotEmpty) ...[
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.auto_awesome_rounded,
                          size: 18, color: theme.colorScheme.primary),
                      const SizedBox(width: 8),
                      const Text(
                        'AI Rationale & Audit Summary',
                        style: TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 14),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(rationale, style: const TextStyle(fontSize: 13)),
                  if (diff.highlights.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: diff.highlights
                          .map((h) => Chip(
                                label: Text(h, style: const TextStyle(fontSize: 11)),
                                visualDensity: VisualDensity.compact,
                              ))
                          .toList(),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],

        const Text('Field Comparison',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
        const SizedBox(height: 8),
        ...diff.fields.map((f) => Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(f.label,
                            style: const TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 13)),
                        const Spacer(),
                        if (f.isChanged)
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.amber.withOpacity(0.18),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Text(
                              'CHANGED',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: Colors.amber,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    if (f.isChanged &&
                        (widget.originalSkill != null ||
                            widget.originalPersona != null)) ...[
                      Text('Before: ${f.before}',
                          style: TextStyle(
                              fontSize: 12,
                              color: Colors.redAccent.withOpacity(0.9))),
                      const SizedBox(height: 4),
                    ],
                    Text(
                      f.isChanged &&
                              (widget.originalSkill != null ||
                                  widget.originalPersona != null)
                          ? 'After: ${f.after}'
                          : f.after,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: f.isChanged ? Colors.green : null,
                      ),
                    ),
                  ],
                ),
              ),
            )),

        if (diff.secondaryItems.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(
            _isSkill ? 'Parameters Diff' : 'Scoped Skills Diff',
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
          ),
          const SizedBox(height: 8),
          ...diff.secondaryItems.map((item) => _buildDiffEntryCard(item)),
        ],

        if (diff.steps.isNotEmpty) ...[
          const SizedBox(height: 12),
          const Text(
            'Recipe Steps Diff',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
          ),
          const SizedBox(height: 8),
          ...diff.steps.map((item) => _buildDiffEntryCard(item)),
        ],
      ],
    );
  }

  Widget _buildDiffEntryCard(DiffEntryItem item) {
    Color badgeColor;
    switch (item.status) {
      case 'added':
        badgeColor = Colors.green;
        break;
      case 'removed':
        badgeColor = Colors.redAccent;
        break;
      case 'modified':
        badgeColor = Colors.amber;
        break;
      default:
        badgeColor = Colors.grey;
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(item.title,
                      style: const TextStyle(
                          fontWeight: FontWeight.bold, fontSize: 13)),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: badgeColor.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    item.badge ?? item.status.toUpperCase(),
                    style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: badgeColor),
                  ),
                ),
              ],
            ),
            if (item.beforeText != null && item.status != 'unchanged') ...[
              const SizedBox(height: 4),
              Text('Before: ${item.beforeText}',
                  style: const TextStyle(fontSize: 12, color: Colors.grey)),
            ],
            if (item.afterText != null) ...[
              const SizedBox(height: 4),
              Text(
                item.status == 'modified'
                    ? 'After: ${item.afterText}'
                    : item.afterText!,
                style: const TextStyle(fontSize: 12.5),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDryRunTab(ThemeData theme) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _dryRunPromptCtrl,
          maxLines: 2,
          decoration: const InputDecoration(
            labelText: 'Sample User Command',
            hintText: 'Enter a realistic request to simulate routing & steps',
            border: OutlineInputBorder(),
          ),
        ),
        if (widget.suggestedTestPrompts.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: widget.suggestedTestPrompts.map((p) {
              return ActionChip(
                label: Text(p, style: const TextStyle(fontSize: 11)),
                onPressed: () => setState(() => _dryRunPromptCtrl.text = p),
              );
            }).toList(),
          ),
        ],
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _isDryRunning ? null : _runDryRun,
          icon: _isDryRunning
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white),
                )
              : const Icon(Icons.play_arrow_rounded),
          label: Text(_isDryRunning
              ? 'Simulating...'
              : 'Run Dry-Run Comparison'),
        ),
        const SizedBox(height: 16),

        if (_skillDryRun != null) ...[
          _buildSkillSimCard('Candidate Version', _skillDryRun!.candidate,
              highlight: true),
          if (_skillDryRun!.original != null) ...[
            const SizedBox(height: 12),
            _buildSkillSimCard('Original Version', _skillDryRun!.original!,
                highlight: false),
          ],
        ],

        if (_personaDryRun != null) ...[
          _buildPersonaSimCard(
              'Candidate Persona', _personaDryRun!.candidate, true),
          if (_personaDryRun!.original != null) ...[
            const SizedBox(height: 12),
            _buildPersonaSimCard(
                'Original Persona', _personaDryRun!.original!, false),
          ],
        ],
      ],
    );
  }

  Widget _buildSkillSimCard(
    String label,
    SkillSimulationSnapshot snap, {
    required bool highlight,
  }) {
    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: highlight
              ? Theme.of(context).colorScheme.primary.withOpacity(0.5)
              : Colors.grey.withOpacity(0.25),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(label,
                    style: const TextStyle(
                        fontWeight: FontWeight.bold, fontSize: 14)),
                const Spacer(),
                Chip(
                  label: Text(
                    snap.matched
                        ? 'MATCHED (${(snap.confidence * 100).round()}%)'
                        : 'NO MATCH',
                    style: const TextStyle(fontSize: 10.5),
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            if (snap.note != null) ...[
              const SizedBox(height: 4),
              Text(snap.note!,
                  style: const TextStyle(fontSize: 11.5, color: Colors.orange)),
            ],
            if (snap.extractedParameters.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: snap.extractedParameters.entries
                    .map((e) => Chip(
                          label: Text('${e.key} = "${e.value}"',
                              style: const TextStyle(
                                  fontFamily: 'monospace', fontSize: 11)),
                          visualDensity: VisualDensity.compact,
                        ))
                    .toList(),
              ),
            ],
            if (snap.expansionWarnings.isNotEmpty) ...[
              const SizedBox(height: 8),
              ...snap.expansionWarnings.map((w) => Text(
                    '⚠️ $w',
                    style: const TextStyle(fontSize: 11.5, color: Colors.orange),
                  )),
            ],
            const SizedBox(height: 8),
            const Text('Expanded Recipe Steps:',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
            const SizedBox(height: 6),
            ...snap.expandedSteps.map((rs) => Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${rs.step.stepNumber}. ',
                          style: const TextStyle(
                              fontWeight: FontWeight.bold, fontSize: 12)),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              rs.applyParameters(rs.step.instruction),
                              style: const TextStyle(fontSize: 12),
                            ),
                            if (rs.isFromSubSkill)
                              Text(
                                'From sub-skill: ${rs.sourceSkillName}',
                                style: const TextStyle(
                                    fontSize: 10.5, color: Colors.indigoAccent),
                              ),
                          ],
                        ),
                      ),
                      if (rs.step.requiresConfirmation)
                        const Icon(Icons.shield_rounded,
                            size: 14, color: Colors.amber),
                    ],
                  ),
                )),
          ],
        ),
      ),
    );
  }

  Widget _buildPersonaSimCard(
    String label,
    PersonaSimulationSnapshot snap,
    bool highlight,
  ) {
    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: highlight
              ? Theme.of(context).colorScheme.primary.withOpacity(0.5)
              : Colors.grey.withOpacity(0.25),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label,
                style:
                    const TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
            const SizedBox(height: 6),
            Text(
              'Routed Skill: ${snap.routedSkill != null ? "${snap.routedSkill!.skill.name} (${(snap.routedSkill!.confidence * 100).round()}%)" : "None (direct reasoning)"}',
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
            if (snap.note != null) ...[
              const SizedBox(height: 6),
              Text(snap.note!,
                  style: const TextStyle(fontSize: 12, color: Colors.orange)),
            ],
            if (snap.responsePreview != null) ...[
              const SizedBox(height: 8),
              const Text('Simulated Response Behavior:',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
              const SizedBox(height: 4),
              Text(snap.responsePreview!, style: const TextStyle(fontSize: 12.5)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLiveSandboxTab(ThemeData theme) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.primary.withOpacity(0.08),
            borderRadius: BorderRadius.circular(12),
          ),
          child: const Row(
            children: [
              Icon(Icons.security_rounded, size: 18),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Runs TaskExecutor directly against this candidate without switching active settings or polluting Skill Memory. Confirmation checkpoints remain active.',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _sandboxPromptCtrl,
          maxLines: 2,
          enabled: !_isSandboxRunning,
          decoration: const InputDecoration(
            labelText: 'Live Test Command',
            border: OutlineInputBorder(),
          ),
        ),
        if (_isSkill && _paramCtrls.isNotEmpty) ...[
          const SizedBox(height: 12),
          const Text('Optional Parameter Overrides:',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5)),
          const SizedBox(height: 6),
          ..._paramCtrls.entries.map((entry) => Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: TextField(
                  controller: entry.value,
                  enabled: !_isSandboxRunning,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: '{${entry.key}}',
                    border: const OutlineInputBorder(),
                  ),
                ),
              )),
        ],
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: _isSandboxRunning ? null : _runLiveSandbox,
                icon: const Icon(Icons.play_arrow_rounded),
                label: Text(_isSandboxRunning
                    ? 'Running Live Sandbox...'
                    : 'Test Live on Device'),
              ),
            ),
            if (_isSandboxRunning) ...[
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () => _activeExecutor?.cancel(),
                icon: const Icon(Icons.stop_rounded, color: Colors.redAccent),
                label: const Text('Stop',
                    style: TextStyle(color: Colors.redAccent)),
              ),
            ],
          ],
        ),
        if (_sandboxLogs.isNotEmpty) ...[
          const SizedBox(height: 16),
          const Text('Execution Trace:',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: _sandboxLogs
                  .map((l) => Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text('• $l', style: const TextStyle(fontSize: 12)),
                      ))
                  .toList(),
            ),
          ),
        ],
        if (_sandboxOutcome != null) ...[
          const SizedBox(height: 12),
          Card(
            child: ListTile(
              leading: const Icon(Icons.check_circle_outline_rounded),
              title: const Text('Sandbox Outcome',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              subtitle: Text(_sandboxOutcome!),
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _runRegressionSuite() async {
    if (_isRegressionRunning) return;
    await _goldenService.init();
    final cases =
        _goldenService.getCasesForTarget(_targetType, _resolvedTargetId);
    final cancelToken = CancellationToken();
    setState(() {
      _goldenCases = cases;
      _isRegressionRunning = true;
      _regressionCancelToken = cancelToken;
    });

    try {
      final result = await _evaluationService.runGoldenRegressionSuite(
        targetType: _targetType,
        candidate:
            _isSkill ? widget.candidateSkill! : widget.candidatePersona!,
        original:
            _isSkill ? widget.originalSkill : widget.originalPersona,
        cases: cases,
        includeLlmChecks: _includeLlmRegression,
        cancelToken: cancelToken,
      );
      if (!mounted) return;
      setState(() => _regressionRun = result);
    } finally {
      if (mounted) {
        setState(() {
          _isRegressionRunning = false;
          _regressionCancelToken = null;
        });
      }
    }
  }

  Future<void> _openGoldenCaseDialog({GoldenTestCase? existing}) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final promptCtrl = TextEditingController(
      text: existing?.userPrompt ?? _dryRunPromptCtrl.text.trim(),
    );
    final pkgCtrl =
        TextEditingController(text: existing?.mockScreenPackage ?? '');
    final expectedSkillCtrl = TextEditingController(
      text: existing?.expectedSkillId ?? (_isSkill ? _resolvedTargetId : ''),
    );
    final expectedActionCtrl =
        TextEditingController(text: existing?.expectedAction ?? '');
    final manualParamsCtrl = TextEditingController(
      text: existing != null && existing.manualParameters.isNotEmpty
          ? const JsonEncoder.withIndent('  ')
              .convert(existing.manualParameters)
          : '{}',
    );
    final expectedParamsCtrl = TextEditingController(
      text: existing != null && existing.expectedParamsContains.isNotEmpty
          ? const JsonEncoder.withIndent('  ')
              .convert(existing.expectedParamsContains)
          : '{}',
    );
    final nodesCtrl = TextEditingController(
      text: existing != null && existing.mockScreenNodes.isNotEmpty
          ? const JsonEncoder.withIndent('  ').convert(existing.mockScreenNodes)
          : '[]',
    );

    bool expectNoSkill = existing?.expectNoSkill ?? false;
    bool? expectedRequiresConfirm = existing?.expectedRequiresConfirmation;
    bool runLlmStepCheck = existing?.runLlmStepCheck ?? true;
    String? formError;

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setModalState) => AlertDialog(
          title: Text(existing == null ? 'Add Golden Case' : 'Edit Golden Case'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Case Name',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: promptCtrl,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: 'User Prompt',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: pkgCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Mock Screen Package (optional)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Expect No Skill Match',
                      style: TextStyle(fontSize: 13),
                    ),
                    value: expectNoSkill,
                    onChanged: (val) =>
                        setModalState(() => expectNoSkill = val),
                  ),
                  if (!expectNoSkill) ...[
                    TextField(
                      controller: expectedSkillCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Expected Skill ID (optional)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  DropdownButtonFormField<bool?>(
                    initialValue: expectedRequiresConfirm,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Expected Confirmation Gate',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: const [
                      DropdownMenuItem(value: null, child: Text('Do not assert')),
                      DropdownMenuItem(
                        value: true,
                        child: Text('Requires confirmation'),
                      ),
                      DropdownMenuItem(
                        value: false,
                        child: Text('No confirmation required'),
                      ),
                    ],
                    onChanged: (val) =>
                        setModalState(() => expectedRequiresConfirm = val),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: expectedActionCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Expected Action for LLM Pass (optional)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: manualParamsCtrl,
                    maxLines: 2,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                    decoration: const InputDecoration(
                      labelText: 'Manual Skill Parameters (JSON)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: expectedParamsCtrl,
                    maxLines: 2,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                    decoration: const InputDecoration(
                      labelText: 'Expected Params Contains (JSON)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: nodesCtrl,
                    maxLines: 3,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                    decoration: const InputDecoration(
                      labelText: 'Mock Screen Nodes (JSON array)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Include in LLM Single-Step Pass',
                      style: TextStyle(fontSize: 13),
                    ),
                    value: runLlmStepCheck,
                    onChanged: (val) =>
                        setModalState(() => runLlmStepCheck = val),
                  ),
                  if (formError != null)
                    Text(
                      formError!,
                      style: const TextStyle(color: Colors.red, fontSize: 11.5),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () async {
                final manualParams = <String, String>{};
                final expectedParams = <String, String>{};
                List<Map<String, dynamic>> parsedNodes = const [];
                try {
                  final rawManual = manualParamsCtrl.text.trim();
                  if (rawManual.isNotEmpty) {
                    final decoded = jsonDecode(rawManual);
                    if (decoded is! Map) {
                      setModalState(() =>
                          formError = 'Manual Parameters must be a JSON object.');
                      return;
                    }
                    decoded.forEach((k, v) {
                      if (v != null && v.toString().isNotEmpty) {
                        manualParams[k.toString()] = v.toString();
                      }
                    });
                  }
                  final rawExp = expectedParamsCtrl.text.trim();
                  if (rawExp.isNotEmpty) {
                    final decoded = jsonDecode(rawExp);
                    if (decoded is! Map) {
                      setModalState(() => formError =
                          'Expected Params must be a JSON object.');
                      return;
                    }
                    decoded.forEach((k, v) {
                      if (v != null && v.toString().isNotEmpty) {
                        expectedParams[k.toString()] = v.toString();
                      }
                    });
                  }
                  final rawNodes = nodesCtrl.text.trim();
                  if (rawNodes.isNotEmpty) {
                    final decoded = jsonDecode(rawNodes);
                    if (decoded is! List) {
                      setModalState(() =>
                          formError = 'Mock Nodes must be a JSON array.');
                      return;
                    }
                    parsedNodes = GoldenTestCase.sanitizeScreenNodes(decoded);
                  }
                } catch (_) {
                  setModalState(
                    () => formError = 'Invalid JSON in fixture fields.',
                  );
                  return;
                }

                final testCase = GoldenTestCase(
                  id: existing?.id ??
                      'golden_${DateTime.now().microsecondsSinceEpoch}',
                  targetType: _targetType,
                  targetId: _resolvedTargetId,
                  name: nameCtrl.text.trim().isEmpty
                      ? 'Regression Case'
                      : nameCtrl.text.trim(),
                  userPrompt: promptCtrl.text.trim(),
                  mockScreenPackage: pkgCtrl.text.trim(),
                  mockScreenNodes: parsedNodes,
                  mockTriggerPayload: existing?.mockTriggerPayload,
                  manualParameters: manualParams,
                  priorActionHistory: existing?.priorActionHistory,
                  previousActionResult: existing?.previousActionResult,
                  recipeStepIndex: existing?.recipeStepIndex,
                  expectedSkillId: expectNoSkill ||
                          expectedSkillCtrl.text.trim().isEmpty
                      ? null
                      : expectedSkillCtrl.text.trim(),
                  expectNoSkill: expectNoSkill,
                  expectedParamsContains: expectedParams,
                  expectedAction: expectedActionCtrl.text.trim().isEmpty
                      ? null
                      : expectedActionCtrl.text.trim(),
                  expectedRequiresConfirmation: expectedRequiresConfirm,
                  isEnabled: existing?.isEnabled ?? true,
                  runLlmStepCheck: runLlmStepCheck,
                  createdAt: existing?.createdAt ?? DateTime.now(),
                );
                await _goldenService.saveCase(testCase);
                if (mounted) {
                  setState(() => _regressionRun = null);
                }
                if (!dialogCtx.mounted) return;
                Navigator.pop(dialogCtx);
              },
              child: const Text('Save Case'),
            ),
          ],
        ),
      ),
    );
    nameCtrl.dispose();
    promptCtrl.dispose();
    pkgCtrl.dispose();
    expectedSkillCtrl.dispose();
    expectedActionCtrl.dispose();
    manualParamsCtrl.dispose();
    expectedParamsCtrl.dispose();
    nodesCtrl.dispose();
  }

  Widget _buildRegressionTab(ThemeData theme) {
    final enabledCount = _goldenCases.where((c) => c.isEnabled).length;
    final resultsByCaseId = {
      if (_regressionRun != null)
        for (final r in _regressionRun!.caseResults) r.testCase.id: r,
    };

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Target Fixture Key: $_resolvedTargetId (${_goldenCases.length} case${_goldenCases.length == 1 ? '' : 's'})',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    _includeLlmRegression
                        ? 'Include LLM Step Checks'
                        : 'Offline Deterministic Only',
                    style: const TextStyle(fontSize: 13.5),
                  ),
                  subtitle: Text(
                    _includeLlmRegression
                        ? 'Runs offline routing/gates plus single-step LLM decision checks (tokens used).'
                        : 'Zero HTTP calls & zero tokens: verifies keyword routing, sub-skill expansion & confirmation gates.',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                  value: _includeLlmRegression,
                  onChanged: _isRegressionRunning
                      ? null
                      : (val) => setState(() {
                            _includeLlmRegression = val;
                            _regressionRun = null;
                          }),
                ),
                if (_includeLlmRegression && !widget.aiService.isConfigured)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'API key is not configured — LLM step checks will be skipped while offline checks run.',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Colors.orange.shade700,
                      ),
                    ),
                  ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: (_isRegressionRunning || enabledCount == 0)
                          ? null
                          : _runRegressionSuite,
                      icon: _isRegressionRunning
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(_isRegressionRunning
                          ? 'Running...'
                          : 'Run Suite ($enabledCount)'),
                    ),
                    if (_isRegressionRunning)
                      OutlinedButton.icon(
                        onPressed: () => _regressionCancelToken?.cancel(),
                        icon: const Icon(
                          Icons.stop_rounded,
                          size: 18,
                          color: Colors.redAccent,
                        ),
                        label: const Text(
                          'Stop',
                          style: TextStyle(color: Colors.redAccent),
                        ),
                      ),
                    OutlinedButton.icon(
                      onPressed: _isRegressionRunning
                          ? null
                          : () => _openGoldenCaseDialog(),
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('Add Case'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_regressionRun != null) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _summaryChip('Passed: ${_regressionRun!.passedCount}', Colors.green),
              _summaryChip(
                'Regressed: ${_regressionRun!.regressedCount}',
                Colors.red,
              ),
              _summaryChip(
                'Improved: ${_regressionRun!.improvedCount}',
                Colors.teal,
              ),
              _summaryChip(
                'Failed: ${_regressionRun!.failedCount}',
                Colors.deepOrange,
              ),
              _summaryChip(
                'Skipped: ${_regressionRun!.skippedCount}',
                Colors.grey,
              ),
              if (_regressionRun!.cancelled)
                _summaryChip('CANCELLED', Colors.amber),
            ],
          ),
        ],
        const SizedBox(height: 12),
        if (_goldenCases.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'No golden test cases for "$_resolvedTargetId" yet.\nTap "Add Case" above or use "Save Step as Golden Case" from Task History.',
                style: const TextStyle(fontSize: 12.5),
              ),
            ),
          )
        else
          ..._goldenCases.map((c) {
            final res = resultsByCaseId[c.id];
            return Card(
              margin: const EdgeInsets.only(bottom: 10),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            c.name,
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                        if (res != null) _buildVerdictPill(res.verdict),
                        Switch(
                          value: c.isEnabled,
                          onChanged: _isRegressionRunning
                              ? null
                              : (val) async {
                                  await _goldenService.toggleCaseEnabled(
                                    c.id,
                                    val,
                                  );
                                  if (mounted) {
                                    setState(() => _regressionRun = null);
                                  }
                                },
                        ),
                      ],
                    ),
                    Text(
                      c.userPrompt,
                      style: const TextStyle(fontSize: 12),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (c.expectNoSkill)
                          _summaryChip('expectNoSkill', Colors.indigo)
                        else if (c.expectedSkillId != null)
                          _summaryChip(
                            'skill: ${c.expectedSkillId}',
                            Colors.indigo,
                          ),
                        if (c.expectedAction != null)
                          _summaryChip(
                            'action: ${c.expectedAction}',
                            Colors.deepPurple,
                          ),
                        if (c.expectedRequiresConfirmation != null)
                          _summaryChip(
                            'confirm: ${c.expectedRequiresConfirmation}',
                            Colors.amber,
                          ),
                        if (c.mockScreenNodes.isNotEmpty)
                          _summaryChip(
                            'nodes: ${c.mockScreenNodes.length}',
                            Colors.blueGrey,
                          ),
                      ],
                    ),
                    if (res != null) ...[
                      const SizedBox(height: 8),
                      const Divider(height: 1),
                      const SizedBox(height: 6),
                      if (res.hasOriginalBaseline)
                        Text(
                          'Original: ${res.originalPassed ? "PASS" : "FAIL"}${res.originalSummary != null ? " (${res.originalSummary})" : ""}',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: res.originalPassed
                                ? Colors.green.shade700
                                : Colors.redAccent,
                          ),
                        ),
                      Text(
                        'Candidate: ${res.candidatePassed ? "PASS" : "FAIL"}${res.candidateSummary != null ? " (${res.candidateSummary})" : ""}',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: res.candidatePassed
                              ? Colors.green.shade700
                              : Colors.redAccent,
                        ),
                      ),
                      if (res.candidateAction != null)
                        Text(
                          'LLM Action: ${res.candidateAction}',
                          style: const TextStyle(
                            fontSize: 11,
                            fontFamily: 'monospace',
                          ),
                        ),
                      if (res.llmNote != null)
                        Text(
                          res.llmNote!,
                          style: const TextStyle(
                            fontSize: 11,
                            fontStyle: FontStyle.italic,
                            color: Colors.grey,
                          ),
                        ),
                      for (final err in res.offlineFailures)
                        Text(
                          '• $err',
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: Colors.redAccent,
                          ),
                        ),
                    ],
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        IconButton(
                          icon: const Icon(Icons.edit_outlined, size: 18),
                          tooltip: 'Edit case',
                          onPressed: _isRegressionRunning
                              ? null
                              : () => _openGoldenCaseDialog(existing: c),
                        ),
                        IconButton(
                          icon: const Icon(
                            Icons.delete_outline,
                            size: 18,
                            color: Colors.redAccent,
                          ),
                          tooltip: 'Delete case',
                          onPressed: _isRegressionRunning
                              ? null
                              : () async {
                                  await _goldenService.deleteCase(c.id);
                                  if (mounted) {
                                    setState(() => _regressionRun = null);
                                  }
                                },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          }),
      ],
    );
  }

  Widget _summaryChip(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }

  Widget _buildVerdictPill(GoldenCaseVerdict verdict) {
    final color = switch (verdict) {
      GoldenCaseVerdict.passed => Colors.green,
      GoldenCaseVerdict.improved => Colors.teal,
      GoldenCaseVerdict.regressed => Colors.red,
      GoldenCaseVerdict.failed => Colors.deepOrange,
      GoldenCaseVerdict.skipped => Colors.grey,
    };
    return _summaryChip(verdict.name.toUpperCase(), color);
  }
}
