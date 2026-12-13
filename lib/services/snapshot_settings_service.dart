import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Controls when pre-action visual thumbnails and detailed target bounds are
/// captured during [TaskExecutor] UI steps.
enum SnapshotCaptureMode {
  /// Disabled completely: zero thumbnail IPC, zero detailed bounds, zero
  /// in-memory buffers, and zero disk/JSONL visual data.
  off('off', 'Off'),

  /// Buffers up to 3 compressed pre-action frames in memory and persists only
  /// on failed steps or non-sensitive HITL prompts.
  failuresAndHitl('failures_and_hitl', 'Failures & HITL Only'),

  /// Persists every non-sensitive UI step thumbnail (respecting OS cooldown).
  everyStep('every_step', 'Every UI Step');

  final String storageValue;
  final String label;

  const SnapshotCaptureMode(this.storageValue, this.label);

  static SnapshotCaptureMode fromStorage(String? raw) {
    for (final mode in values) {
      if (mode.storageValue == raw) return mode;
    }
    return SnapshotCaptureMode.off;
  }
}

/// Persists and exposes Visual Step Snapshots activation, retention, and
/// package-exclusion preferences across UI, background runtime, and overlay
/// isolates.
class SnapshotSettingsService {
  static final SnapshotSettingsService _instance =
      SnapshotSettingsService._internal();
  factory SnapshotSettingsService() => _instance;
  SnapshotSettingsService._internal();

  static const String prefCaptureMode = 'snapshot_capture_mode';
  static const String prefRetentionDays = 'snapshot_retention_days';
  static const String prefMaxMb = 'snapshot_max_mb';
  static const String prefExcludedPackages = 'snapshot_excluded_packages';

  static const SnapshotCaptureMode defaultCaptureMode = SnapshotCaptureMode.off;
  static const int minRetentionDays = 1;
  static const int maxRetentionDays = 90;
  static const int defaultRetentionDays = 7;

  static const int minMaxMb = 10;
  static const int maxMaxMb = 500;
  static const int defaultMaxMb = 50;

  SnapshotCaptureMode _captureMode = defaultCaptureMode;
  int _retentionDays = defaultRetentionDays;
  int _maxMb = defaultMaxMb;
  List<String> _excludedPackages = const [];
  bool _initialized = false;
  bool _skipDiskIoForTest = false;

  /// Incremented whenever snapshot settings change so listeners refresh cleanly.
  final ValueNotifier<int> settingsChangedNotifier = ValueNotifier<int>(0);

  SnapshotCaptureMode get captureMode => _captureMode;
  bool get isEnabled => _captureMode != SnapshotCaptureMode.off;
  int get retentionDays => _retentionDays;
  int get maxMb => _maxMb;
  List<String> get excludedPackages => List.unmodifiable(_excludedPackages);

  /// Returns `true` if any visible application window matches an excluded package.
  bool isAnyPackageExcluded(Iterable<String> packages) {
    if (_excludedPackages.isEmpty) return false;
    final excludedSet = _excludedPackages.map((p) => p.trim().toLowerCase()).toSet();
    for (final pkg in packages) {
      if (excludedSet.contains(pkg.trim().toLowerCase())) {
        return true;
      }
    }
    return false;
  }

  @visibleForTesting
  void configureForTest({
    SnapshotCaptureMode captureMode = defaultCaptureMode,
    int retentionDays = defaultRetentionDays,
    int maxMb = defaultMaxMb,
    List<String> excludedPackages = const [],
    bool initialized = true,
    bool skipDiskIo = true,
  }) {
    _captureMode = captureMode;
    _retentionDays = retentionDays.clamp(minRetentionDays, maxRetentionDays);
    _maxMb = maxMb.clamp(minMaxMb, maxMaxMb);
    _excludedPackages = _normalizePackages(excludedPackages);
    _initialized = initialized;
    _skipDiskIoForTest = skipDiskIo;
  }

  static List<String> _normalizePackages(List<String> packages) {
    final cleaned = packages
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toSet()
        .toList()
      ..sort();
    return List.unmodifiable(cleaned);
  }

  Future<void> init({bool forceReload = false}) async {
    if (_skipDiskIoForTest) return;
    if (_initialized && !forceReload) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (forceReload) {
        await prefs.reload();
      }
      _captureMode =
          SnapshotCaptureMode.fromStorage(prefs.getString(prefCaptureMode));
      final savedDays = prefs.getInt(prefRetentionDays);
      _retentionDays = savedDays != null
          ? savedDays.clamp(minRetentionDays, maxRetentionDays)
          : defaultRetentionDays;
      final savedMaxMb = prefs.getInt(prefMaxMb);
      _maxMb = savedMaxMb != null
          ? savedMaxMb.clamp(minMaxMb, maxMaxMb)
          : defaultMaxMb;
      _excludedPackages = _normalizePackages(
        prefs.getStringList(prefExcludedPackages) ?? const [],
      );
      _initialized = true;
    } catch (_) {
      _initialized = true;
    }
  }

  Future<void> saveSettings({
    SnapshotCaptureMode? captureMode,
    int? retentionDays,
    int? maxMb,
    List<String>? excludedPackages,
  }) async {
    if (captureMode != null) {
      _captureMode = captureMode;
    }
    if (retentionDays != null) {
      _retentionDays = retentionDays.clamp(minRetentionDays, maxRetentionDays);
    }
    if (maxMb != null) {
      _maxMb = maxMb.clamp(minMaxMb, maxMaxMb);
    }
    if (excludedPackages != null) {
      _excludedPackages = _normalizePackages(excludedPackages);
    }
    _initialized = true;
    settingsChangedNotifier.value++;

    if (_skipDiskIoForTest) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefCaptureMode, _captureMode.storageValue);
      await prefs.setInt(prefRetentionDays, _retentionDays);
      await prefs.setInt(prefMaxMb, _maxMb);
      await prefs.setStringList(prefExcludedPackages, _excludedPackages);
    } catch (_) {}
  }
}
