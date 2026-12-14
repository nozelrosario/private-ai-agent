import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'snapshot_settings_service.dart';

/// Lightweight pre-action thumbnail entry held in memory per `runId` until
/// committed on failure / non-sensitive HITL (or discarded).
class BufferedStepSnapshot {
  final int stepNumber;
  final Uint8List jpegBytes;
  final int screenWidth;
  final int screenHeight;
  final String? screenPackage;
  final DateTime capturedAt;

  const BufferedStepSnapshot({
    required this.stepNumber,
    required this.jpegBytes,
    required this.screenWidth,
    required this.screenHeight,
    this.screenPackage,
    required this.capturedAt,
  });
}

/// Manages per-run pre-action compressed JPEG ring buffers and prunable
/// `cacheDir/task_snapshots/<runId>/step_<n>.jpg` disk storage.
class TaskSnapshotService {
  static final TaskSnapshotService _instance = TaskSnapshotService._internal();
  factory TaskSnapshotService() => _instance;
  TaskSnapshotService._internal();

  static const int maxBufferedFramesPerRun = 3;
  static const String snapshotsFolderName = 'task_snapshots';

  final Map<String, List<BufferedStepSnapshot>> _buffersByRun = {};
  final Set<String> _activeRunIds = {};

  Future<Directory> Function()? _directoryProviderForTest;
  DateTime Function() _now = DateTime.now;
  bool _skipDiskIoForTest = false;

  /// Incremented when disk snapshots change (commit, prune, clear).
  final ValueNotifier<int> diskChangedNotifier = ValueNotifier<int>(0);

  @visibleForTesting
  void configureForTest({
    Future<Directory> Function()? directoryProvider,
    DateTime Function()? clock,
    bool skipDiskIo = false,
  }) {
    _directoryProviderForTest = directoryProvider;
    _now = clock ?? DateTime.now;
    _skipDiskIoForTest = skipDiskIo;
    _buffersByRun.clear();
    _activeRunIds.clear();
  }

  @visibleForTesting
  List<BufferedStepSnapshot> debugBufferedFramesForRun(String runId) =>
      List.unmodifiable(_buffersByRun[runId] ?? const []);

  Future<Directory> _snapshotsRootDir() async {
    final baseDir = _directoryProviderForTest != null
        ? await _directoryProviderForTest!()
        : await getTemporaryDirectory();
    return Directory('${baseDir.path}/$snapshotsFolderName');
  }

  /// Marks [runId] as active so background pruning never evicts its folder
  /// mid-execution.
  void registerActiveRun(String runId) {
    if (runId.isEmpty) return;
    _activeRunIds.add(runId);
  }

  /// Buffers a compressed pre-action JPEG frame for [runId], keeping at most
  /// [maxBufferedFramesPerRun] recent frames in memory.
  void bufferFrame(
    String runId, {
    required int stepNumber,
    required Uint8List jpegBytes,
    required int screenWidth,
    required int screenHeight,
    String? screenPackage,
  }) {
    if (runId.isEmpty || jpegBytes.isEmpty) return;
    _activeRunIds.add(runId);
    final ring = _buffersByRun.putIfAbsent(runId, () => <BufferedStepSnapshot>[]);
    ring.removeWhere((e) => e.stepNumber == stepNumber);
    ring.add(
      BufferedStepSnapshot(
        stepNumber: stepNumber,
        jpegBytes: jpegBytes,
        screenWidth: screenWidth,
        screenHeight: screenHeight,
        screenPackage: screenPackage,
        capturedAt: _now(),
      ),
    );
    while (ring.length > maxBufferedFramesPerRun) {
      ring.removeAt(0);
    }
  }

  /// Clears only the most recent frame matching [stepNumber] (or clears any
  /// un-committed trailing frame when the current step skipped capture so a
  /// stale N-1 frame cannot leak onto step N's trace).
  void clearCurrentStepFrame(String runId, {int? stepNumber}) {
    final ring = _buffersByRun[runId];
    if (ring == null || ring.isEmpty) return;
    if (stepNumber != null) {
      ring.removeWhere((e) => e.stepNumber == stepNumber);
    } else {
      ring.clear();
    }
  }

  /// Removes all buffered frames and active mark for [runId].
  void discardRun(String runId) {
    _buffersByRun.remove(runId);
    _activeRunIds.remove(runId);
  }

  /// Clears every in-memory buffer across all runs (e.g., when switching to `Off`).
  void discardAllBuffers() {
    _buffersByRun.clear();
  }

  /// Writes a single captured [frame] directly to disk and returns its relative
  /// path (`<runId>/step_<n>.jpg`), or `null` if skipped/failed.
  Future<String?> commitFrame(
    String runId,
    BufferedStepSnapshot frame,
  ) async {
    if (_skipDiskIoForTest || runId.isEmpty || frame.jpegBytes.isEmpty) {
      return null;
    }
    try {
      final root = await _snapshotsRootDir();
      final runDir = Directory('${root.path}/$runId');
      if (!await runDir.exists()) {
        await runDir.create(recursive: true);
      }
      final relPath = '$runId/step_${frame.stepNumber}.jpg';
      final file = File('${root.path}/$relPath');
      await file.writeAsBytes(frame.jpegBytes, flush: true);
      diskChangedNotifier.value++;
      return relPath;
    } catch (_) {
      return null;
    }
  }

  /// Commits all currently buffered frames in [runId]'s ring buffer to disk
  /// (for wrong-tap diagnosis) and clears the in-memory ring buffer afterward.
  /// Returns a map from `stepNumber` to relative `snapshot_path`.
  Future<Map<int, String>> commitBufferedFrames(String runId) async {
    final ring = _buffersByRun.remove(runId);
    if (ring == null || ring.isEmpty) return const {};
    if (_skipDiskIoForTest) return const {};

    final committed = <int, String>{};
    for (final frame in ring) {
      final relPath = await commitFrame(runId, frame);
      if (relPath != null) {
        committed[frame.stepNumber] = relPath;
      }
    }
    return committed;
  }

  /// Commits and removes only the specified [stepNumber] from [runId]'s buffer.
  Future<String?> commitStepFromBuffer(String runId, int stepNumber) async {
    final ring = _buffersByRun[runId];
    if (ring == null || ring.isEmpty) return null;
    final idx = ring.indexWhere((e) => e.stepNumber == stepNumber);
    if (idx < 0) return null;
    final frame = ring.removeAt(idx);
    return commitFrame(runId, frame);
  }

  /// Resolves a relative `snapshot_path` (`<runId>/step_<n>.jpg`) into a [File].
  Future<File?> resolveSnapshotFile(String? relativePath) async {
    if (relativePath == null || relativePath.trim().isEmpty) return null;
    final sanitized = relativePath.trim().replaceAll('..', '');
    if (sanitized.isEmpty) return null;
    final root = await _snapshotsRootDir();
    return File('${root.path}/$sanitized');
  }

  /// Deletes the snapshot directory for a single [runId].
  Future<void> deleteRun(String runId) async {
    _buffersByRun.remove(runId);
    _activeRunIds.remove(runId);
    if (_skipDiskIoForTest || runId.trim().isEmpty) return;
    try {
      final root = await _snapshotsRootDir();
      final runDir = Directory('${root.path}/$runId');
      if (await runDir.exists()) {
        await runDir.delete(recursive: true);
        diskChangedNotifier.value++;
      }
    } catch (_) {}
  }

  /// Deletes snapshot directories for every run in [runIds].
  Future<void> deleteRuns(Iterable<String> runIds) async {
    for (final id in runIds) {
      await deleteRun(id);
    }
  }

  /// Removes all committed snapshot directories on disk and clears buffers.
  Future<void> clearAll() async {
    _buffersByRun.clear();
    if (_skipDiskIoForTest) return;
    try {
      final root = await _snapshotsRootDir();
      if (await root.exists()) {
        await root.delete(recursive: true);
      }
      diskChangedNotifier.value++;
    } catch (_) {}
  }

  /// Returns total disk usage in bytes across `task_snapshots/`.
  Future<int> getDiskUsageBytes() async {
    if (_skipDiskIoForTest) return 0;
    try {
      final root = await _snapshotsRootDir();
      if (!await root.exists()) return 0;
      var total = 0;
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          total += await entity.length();
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Prunes snapshot folders older than [retentionDays] and then evicts oldest
  /// non-active `<runId>` folders FIFO until total bytes `<= maxMb * 1024 * 1024`.
  Future<void> pruneByPolicy({
    int? retentionDays,
    int? maxMb,
    Set<String> keepRunIds = const {},
  }) async {
    if (_skipDiskIoForTest) return;
    try {
      final root = await _snapshotsRootDir();
      if (!await root.exists()) return;

      final settings = SnapshotSettingsService();
      final days = (retentionDays ?? settings.retentionDays)
          .clamp(SnapshotSettingsService.minRetentionDays, SnapshotSettingsService.maxRetentionDays);
      final capBytes = (maxMb ?? settings.maxMb)
              .clamp(SnapshotSettingsService.minMaxMb, SnapshotSettingsService.maxMaxMb) *
          1024 *
          1024;
      final cutoff = _now().subtract(Duration(days: days));

      final entries = <({Directory dir, DateTime modified, int sizeBytes})>[];
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) {
          if (entity is File) {
            try {
              await entity.delete();
            } catch (_) {}
          }
          continue;
        }
        final folderName = entity.path.split(Platform.pathSeparator).last;
        final isProtected =
            _activeRunIds.contains(folderName) || keepRunIds.contains(folderName);

        var folderSize = 0;
        DateTime? latestMtime;
        await for (final child in entity.list(recursive: true, followLinks: false)) {
          if (child is File) {
            final stat = await child.stat();
            folderSize += stat.size;
            if (latestMtime == null || stat.modified.isAfter(latestMtime)) {
              latestMtime = stat.modified;
            }
          }
        }

        if (folderSize == 0) {
          if (!isProtected) {
            try {
              await entity.delete(recursive: true);
            } catch (_) {}
          }
          continue;
        }

        final mtime = latestMtime ?? (await entity.stat()).modified;
        if (!isProtected && mtime.isBefore(cutoff)) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
          continue;
        }
        entries.add((dir: entity, modified: mtime, sizeBytes: folderSize));
      }

      var totalBytes = entries.fold<int>(0, (sum, e) => sum + e.sizeBytes);
      if (totalBytes > capBytes) {
        entries.sort((a, b) => a.modified.compareTo(b.modified));
        for (final entry in entries) {
          if (totalBytes <= capBytes) break;
          final folderName = entry.dir.path.split(Platform.pathSeparator).last;
          if (_activeRunIds.contains(folderName) ||
              keepRunIds.contains(folderName)) {
            continue;
          }
          try {
            await entry.dir.delete(recursive: true);
            totalBytes -= entry.sizeBytes;
          } catch (_) {}
        }
      }
      diskChangedNotifier.value++;
    } catch (_) {}
  }
}
