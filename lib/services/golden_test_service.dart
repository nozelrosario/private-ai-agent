import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../models/golden_test.dart';

/// Local-only persistence manager for golden regression fixtures (`golden_tests.json`).
///
/// Intentionally excluded from [TransferBundleService] so captured personal
/// screen dumps and fixtures never leave the device in exports.
class GoldenTestService {
  static final GoldenTestService _instance = GoldenTestService._internal();
  factory GoldenTestService() => _instance;
  GoldenTestService._internal();

  static const int maxCasesPerTarget = 50;

  List<GoldenTestCase> _cases = [];
  bool _isLoaded = false;
  bool _skipDiskIoForTest = false;
  bool _isConfiguredForTest = false;
  Future<Directory> Function()? _directoryProvider;

  final ValueNotifier<int> casesChangedNotifier = ValueNotifier(0);

  bool get isConfiguredForTest => _isConfiguredForTest;

  /// Canonical target ID invariant so AI drafts resolve against parent fixtures.
  static String resolveTargetId({
    String? originalId,
    String? draftOfId,
    required String candidateId,
  }) {
    if (originalId != null && originalId.trim().isNotEmpty) {
      return originalId.trim();
    }
    if (draftOfId != null && draftOfId.trim().isNotEmpty) {
      return draftOfId.trim();
    }
    return candidateId.trim();
  }

  @visibleForTesting
  void configureForTest({
    List<GoldenTestCase>? initialCases,
    Future<Directory> Function()? directoryProvider,
    bool skipDiskIo = false,
  }) {
    _cases = initialCases != null
        ? initialCases.map((c) => _sanitizeCase(c)).toList()
        : [];
    _directoryProvider = directoryProvider;
    _skipDiskIoForTest = skipDiskIo;
    _isConfiguredForTest = true;
    _isLoaded = true;
    casesChangedNotifier.value++;
  }

  Future<File> get _localFile async {
    final directory = _directoryProvider != null
        ? await _directoryProvider!()
        : await getApplicationDocumentsDirectory();
    return File('${directory.path}/golden_tests.json');
  }

  Future<void> init() async {
    if (_isLoaded) return;
    try {
      final file = await _localFile;
      if (await file.exists()) {
        final content = await file.readAsString();
        if (content.trim().isNotEmpty) {
          final decoded = jsonDecode(content);
          if (decoded is List) {
            _cases = decoded
                .whereType<Map>()
                .map((item) =>
                    GoldenTestCase.fromJson(Map<String, dynamic>.from(item)))
                .toList();
          }
        }
      }
    } catch (_) {
      // Fall back to empty fixture list on corrupt/unavailable storage.
    }
    _isLoaded = true;
    casesChangedNotifier.value++;
  }

  List<GoldenTestCase> getAllCases() => List.unmodifiable(_cases);

  List<GoldenTestCase> getCasesForTarget(
    GoldenTargetType targetType,
    String targetId,
  ) {
    final normalizedId = targetId.trim();
    if (normalizedId.isEmpty) return const [];
    final matching = _cases
        .where((c) => c.targetType == targetType && c.targetId == normalizedId)
        .toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return matching;
  }

  Future<void> saveCase(GoldenTestCase testCase) async {
    await init();
    final sanitized = _sanitizeCase(testCase);
    final idx = _cases.indexWhere((c) => c.id == sanitized.id);
    if (idx >= 0) {
      _cases[idx] = sanitized;
    } else {
      final existingForTarget = _cases
          .where((c) =>
              c.targetType == sanitized.targetType &&
              c.targetId == sanitized.targetId)
          .toList()
        ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      if (existingForTarget.length >= maxCasesPerTarget) {
        final evictCount = existingForTarget.length - maxCasesPerTarget + 1;
        final evictIds =
            existingForTarget.take(evictCount).map((c) => c.id).toSet();
        _cases.removeWhere((c) => evictIds.contains(c.id));
      }
      _cases.add(sanitized);
    }
    await _saveAll();
    casesChangedNotifier.value++;
  }

  Future<void> toggleCaseEnabled(String id, bool enabled) async {
    await init();
    final idx = _cases.indexWhere((c) => c.id == id);
    if (idx < 0) return;
    _cases[idx] = _cases[idx].copyWith(isEnabled: enabled);
    await _saveAll();
    casesChangedNotifier.value++;
  }

  Future<void> deleteCase(String id) async {
    await init();
    final before = _cases.length;
    _cases.removeWhere((c) => c.id == id);
    if (_cases.length != before) {
      await _saveAll();
      casesChangedNotifier.value++;
    }
  }

  /// Removes all fixtures associated with [targetType] + [targetId].
  Future<int> deleteCasesForTarget(
    GoldenTargetType targetType,
    String targetId,
  ) async {
    await init();
    final normalizedId = targetId.trim();
    final before = _cases.length;
    _cases.removeWhere(
      (c) => c.targetType == targetType && c.targetId == normalizedId,
    );
    final removed = before - _cases.length;
    if (removed > 0) {
      await _saveAll();
      casesChangedNotifier.value++;
    }
    return removed;
  }

  /// Removes all fixtures belonging to [targetType] (e.g., on full reset).
  Future<int> deleteAllForType(GoldenTargetType targetType) async {
    await init();
    final before = _cases.length;
    _cases.removeWhere((c) => c.targetType == targetType);
    final removed = before - _cases.length;
    if (removed > 0) {
      await _saveAll();
      casesChangedNotifier.value++;
    }
    return removed;
  }

  GoldenTestCase _sanitizeCase(GoldenTestCase input) {
    return input.copyWith(
      targetId: input.targetId.trim(),
      name: input.name.trim().isEmpty ? 'Untitled Case' : input.name.trim(),
      mockScreenPackage: input.mockScreenPackage.trim(),
      mockScreenNodes: GoldenTestCase.sanitizeScreenNodes(input.mockScreenNodes),
    );
  }

  Future<void> _saveAll() async {
    if (_skipDiskIoForTest) return;
    try {
      final file = await _localFile;
      final encoded = jsonEncode(_cases.map((c) => c.toJson()).toList());
      await file.writeAsString(encoded, flush: true);
    } catch (_) {
      // Ignore write failures in read-only/uninitialized test environments.
    }
  }
}
