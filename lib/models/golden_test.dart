import 'dart:async';

/// Whether a golden regression fixture targets a skill or an agent persona.
enum GoldenTargetType {
  skill,
  persona,
}

/// Overall comparison verdict for a single golden test case.
enum GoldenCaseVerdict {
  passed,
  regressed,
  improved,
  failed,
  skipped,
}

/// Cooperative cancellation signal for long-running regression suite runs.
class CancellationToken {
  bool _cancelled = false;
  final Completer<void> _completer = Completer<void>();

  bool get isCancelled => _cancelled;
  Future<void> get cancelledFuture => _completer.future;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    if (!_completer.isCompleted) {
      _completer.complete();
    }
  }
}

/// Local regression fixture containing a user prompt, frozen screen snapshot,
/// optional execution context, and deterministic + single-step assertions.
class GoldenTestCase {
  static const int defaultMaxNodes = 60;
  static const int defaultMaxFieldChars = 120;

  final String id;
  final GoldenTargetType targetType;
  final String targetId;
  final String name;
  final String userPrompt;
  final String mockScreenPackage;
  final List<Map<String, dynamic>> mockScreenNodes;
  final Map<String, dynamic>? mockTriggerPayload;
  final Map<String, String> manualParameters;
  final List<Map<String, dynamic>>? priorActionHistory;
  final String? previousActionResult;
  final int? recipeStepIndex;
  final String? expectedSkillId;
  final bool expectNoSkill;
  final Map<String, String> expectedParamsContains;
  final String? expectedAction;
  final bool? expectedRequiresConfirmation;
  final bool isEnabled;
  final bool runLlmStepCheck;
  final DateTime createdAt;

  const GoldenTestCase({
    required this.id,
    required this.targetType,
    required this.targetId,
    required this.name,
    required this.userPrompt,
    this.mockScreenPackage = '',
    this.mockScreenNodes = const [],
    this.mockTriggerPayload,
    this.manualParameters = const {},
    this.priorActionHistory,
    this.previousActionResult,
    this.recipeStepIndex,
    this.expectedSkillId,
    this.expectNoSkill = false,
    this.expectedParamsContains = const {},
    this.expectedAction,
    this.expectedRequiresConfirmation,
    this.isEnabled = true,
    this.runLlmStepCheck = true,
    required this.createdAt,
  });

  /// Bounds frozen UI nodes to [maxNodes] items and truncates text/desc/id fields.
  static List<Map<String, dynamic>> sanitizeScreenNodes(
    List<dynamic> rawNodes, {
    int maxNodes = defaultMaxNodes,
    int maxFieldChars = defaultMaxFieldChars,
  }) {
    final sanitized = <Map<String, dynamic>>[];
    for (final raw in rawNodes) {
      if (sanitized.length >= maxNodes) break;
      if (raw is! Map) continue;
      final copy = <String, dynamic>{};
      raw.forEach((k, v) {
        final key = k.toString();
        if (v is String) {
          copy[key] = v.length > maxFieldChars
              ? '${v.substring(0, maxFieldChars)}...'
              : v;
        } else {
          copy[key] = v;
        }
      });
      sanitized.add(copy);
    }
    return sanitized;
  }

  GoldenTestCase copyWith({
    String? id,
    GoldenTargetType? targetType,
    String? targetId,
    String? name,
    String? userPrompt,
    String? mockScreenPackage,
    List<Map<String, dynamic>>? mockScreenNodes,
    Map<String, dynamic>? mockTriggerPayload,
    bool clearMockTriggerPayload = false,
    Map<String, String>? manualParameters,
    List<Map<String, dynamic>>? priorActionHistory,
    bool clearPriorActionHistory = false,
    String? previousActionResult,
    bool clearPreviousActionResult = false,
    int? recipeStepIndex,
    bool clearRecipeStepIndex = false,
    String? expectedSkillId,
    bool clearExpectedSkillId = false,
    bool? expectNoSkill,
    Map<String, String>? expectedParamsContains,
    String? expectedAction,
    bool clearExpectedAction = false,
    bool? expectedRequiresConfirmation,
    bool clearExpectedRequiresConfirmation = false,
    bool? isEnabled,
    bool? runLlmStepCheck,
    DateTime? createdAt,
  }) {
    return GoldenTestCase(
      id: id ?? this.id,
      targetType: targetType ?? this.targetType,
      targetId: targetId ?? this.targetId,
      name: name ?? this.name,
      userPrompt: userPrompt ?? this.userPrompt,
      mockScreenPackage: mockScreenPackage ?? this.mockScreenPackage,
      mockScreenNodes: mockScreenNodes != null
          ? sanitizeScreenNodes(mockScreenNodes)
          : this.mockScreenNodes,
      mockTriggerPayload: clearMockTriggerPayload
          ? null
          : (mockTriggerPayload ?? this.mockTriggerPayload),
      manualParameters: manualParameters ?? this.manualParameters,
      priorActionHistory: clearPriorActionHistory
          ? null
          : (priorActionHistory ?? this.priorActionHistory),
      previousActionResult: clearPreviousActionResult
          ? null
          : (previousActionResult ?? this.previousActionResult),
      recipeStepIndex: clearRecipeStepIndex
          ? null
          : (recipeStepIndex ?? this.recipeStepIndex),
      expectedSkillId: clearExpectedSkillId
          ? null
          : (expectedSkillId ?? this.expectedSkillId),
      expectNoSkill: expectNoSkill ?? this.expectNoSkill,
      expectedParamsContains:
          expectedParamsContains ?? this.expectedParamsContains,
      expectedAction:
          clearExpectedAction ? null : (expectedAction ?? this.expectedAction),
      expectedRequiresConfirmation: clearExpectedRequiresConfirmation
          ? null
          : (expectedRequiresConfirmation ?? this.expectedRequiresConfirmation),
      isEnabled: isEnabled ?? this.isEnabled,
      runLlmStepCheck: runLlmStepCheck ?? this.runLlmStepCheck,
      createdAt: createdAt ?? this.createdAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'targetType': targetType.name,
        'targetId': targetId,
        'name': name,
        'userPrompt': userPrompt,
        'mockScreenPackage': mockScreenPackage,
        'mockScreenNodes': mockScreenNodes,
        if (mockTriggerPayload != null)
          'mockTriggerPayload': mockTriggerPayload,
        'manualParameters': manualParameters,
        if (priorActionHistory != null)
          'priorActionHistory': priorActionHistory,
        if (previousActionResult != null)
          'previousActionResult': previousActionResult,
        if (recipeStepIndex != null) 'recipeStepIndex': recipeStepIndex,
        if (expectedSkillId != null) 'expectedSkillId': expectedSkillId,
        'expectNoSkill': expectNoSkill,
        'expectedParamsContains': expectedParamsContains,
        if (expectedAction != null) 'expectedAction': expectedAction,
        if (expectedRequiresConfirmation != null)
          'expectedRequiresConfirmation': expectedRequiresConfirmation,
        'isEnabled': isEnabled,
        'runLlmStepCheck': runLlmStepCheck,
        'createdAt': createdAt.toIso8601String(),
      };

  factory GoldenTestCase.fromJson(Map<String, dynamic> json) {
    final targetTypeName = json['targetType'] as String? ?? 'skill';
    final parsedTargetType = GoldenTargetType.values.firstWhere(
      (v) => v.name == targetTypeName,
      orElse: () => GoldenTargetType.skill,
    );

    final rawManual = json['manualParameters'];
    final manualParameters = <String, String>{};
    if (rawManual is Map) {
      rawManual.forEach((k, v) {
        if (v != null) manualParameters[k.toString()] = v.toString();
      });
    }

    final rawExpectedParams = json['expectedParamsContains'];
    final expectedParamsContains = <String, String>{};
    if (rawExpectedParams is Map) {
      rawExpectedParams.forEach((k, v) {
        if (v != null) expectedParamsContains[k.toString()] = v.toString();
      });
    }

    final rawNodes = json['mockScreenNodes'];
    final mockScreenNodes = rawNodes is List
        ? sanitizeScreenNodes(rawNodes)
        : const <Map<String, dynamic>>[];

    final rawHistory = json['priorActionHistory'];
    final priorActionHistory = rawHistory is List
        ? rawHistory
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList()
        : null;

    return GoldenTestCase(
      id: json['id'] as String? ??
          'golden_${DateTime.now().microsecondsSinceEpoch}',
      targetType: parsedTargetType,
      targetId: json['targetId'] as String? ?? '',
      name: json['name'] as String? ?? 'Unnamed Case',
      userPrompt: json['userPrompt'] as String? ?? '',
      mockScreenPackage: json['mockScreenPackage'] as String? ?? '',
      mockScreenNodes: mockScreenNodes,
      mockTriggerPayload: json['mockTriggerPayload'] is Map
          ? Map<String, dynamic>.from(json['mockTriggerPayload'] as Map)
          : null,
      manualParameters: manualParameters,
      priorActionHistory: priorActionHistory,
      previousActionResult: json['previousActionResult'] as String?,
      recipeStepIndex: (json['recipeStepIndex'] as num?)?.toInt(),
      expectedSkillId: json['expectedSkillId'] as String?,
      expectNoSkill: json['expectNoSkill'] as bool? ?? false,
      expectedParamsContains: expectedParamsContains,
      expectedAction: json['expectedAction'] as String?,
      expectedRequiresConfirmation:
          json['expectedRequiresConfirmation'] as bool?,
      isEnabled: json['isEnabled'] as bool? ?? true,
      runLlmStepCheck: json['runLlmStepCheck'] as bool? ?? true,
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ??
          DateTime.now(),
    );
  }
}

/// Evaluation outcome for one [GoldenTestCase].
class GoldenCaseResult {
  final GoldenTestCase testCase;
  final bool hasOriginalBaseline;
  final bool originalPassed;
  final bool candidatePassed;
  final bool offlinePassed;
  final bool llmRan;
  final bool? llmPassed;
  final bool cancelled;
  final GoldenCaseVerdict verdict;
  final List<String> offlineFailures;
  final List<String> originalFailures;
  final String? originalSummary;
  final String? candidateSummary;
  final String? candidateMatchedSkillId;
  final String? candidateAction;
  final Map<String, dynamic>? candidateParams;
  final List<String> candidateWarnings;
  final String? llmNote;

  const GoldenCaseResult({
    required this.testCase,
    required this.hasOriginalBaseline,
    required this.originalPassed,
    required this.candidatePassed,
    required this.offlinePassed,
    this.llmRan = false,
    this.llmPassed,
    this.cancelled = false,
    required this.verdict,
    this.offlineFailures = const [],
    this.originalFailures = const [],
    this.originalSummary,
    this.candidateSummary,
    this.candidateMatchedSkillId,
    this.candidateAction,
    this.candidateParams,
    this.candidateWarnings = const [],
    this.llmNote,
  });
}

/// Aggregated results across an entire golden regression suite run.
class GoldenSuiteRunResult {
  final DateTime executedAt;
  final bool includeLlmChecks;
  final bool cancelled;
  final bool hasOriginalBaseline;
  final List<GoldenCaseResult> caseResults;

  const GoldenSuiteRunResult({
    required this.executedAt,
    required this.includeLlmChecks,
    this.cancelled = false,
    required this.hasOriginalBaseline,
    required this.caseResults,
  });

  int get passedCount => caseResults
      .where((r) =>
          r.verdict == GoldenCaseVerdict.passed ||
          r.verdict == GoldenCaseVerdict.improved)
      .length;

  int get regressedCount =>
      caseResults.where((r) => r.verdict == GoldenCaseVerdict.regressed).length;

  int get improvedCount =>
      caseResults.where((r) => r.verdict == GoldenCaseVerdict.improved).length;

  int get failedCount =>
      caseResults.where((r) => r.verdict == GoldenCaseVerdict.failed).length;

  int get skippedCount =>
      caseResults.where((r) => r.verdict == GoldenCaseVerdict.skipped).length;

  /// True when an existing baseline regressed OR a newly created candidate failed.
  bool get hasBlockingSignals =>
      regressedCount > 0 || (!hasOriginalBaseline && failedCount > 0);
}
