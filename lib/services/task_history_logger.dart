import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'mcp_auth_provider.dart';
import 'task_snapshot_service.dart';

class TaskHistoryLogger {
  static Future<Directory> Function()? _directoryProviderForTest;
  static bool _skipSnapshotCleanupForTest = false;

  @visibleForTesting
  static void configureForTest({
    Future<Directory> Function()? directoryProvider,
    bool skipSnapshotCleanup = false,
  }) {
    _directoryProviderForTest = directoryProvider;
    _skipSnapshotCleanupForTest = skipSnapshotCleanup;
  }

  static Future<File> get _localFile async {
    final directory = _directoryProviderForTest != null
        ? await _directoryProviderForTest!()
        : await getApplicationDocumentsDirectory();
    return File('${directory.path}/task_history.jsonl');
  }

  static dynamic _scrubValue(dynamic value) {
    if (value is String) {
      return McpSecretRedactor.scrubText(value);
    }
    if (value is List) {
      return value.map(_scrubValue).toList();
    }
    if (value is Map) {
      return {
        for (final entry in value.entries)
          entry.key.toString(): _scrubValue(entry.value),
      };
    }
    return value;
  }

  /// Appends a task execution record to the history file and prunes snapshot
  /// folders for any evicted entries past the 100-entry limit.
  static Future<void> logTask(
    String goal,
    String status,
    int totalTokens,
    int steps,
    List<dynamic> trace, {
    String? runId,
  }) async {
    try {
      final file = await _localFile;

      final scrubbedTrace = trace.map(_scrubValue).toList();
      final data = {
        if (runId != null && runId.isNotEmpty) "run_id": runId,
        "goal": McpSecretRedactor.scrubText(goal.trim()),
        "status": status, // "Success", "Failed", "Cancelled"
        "total_tokens": totalTokens,
        "steps_taken": steps,
        "trace": scrubbedTrace,
        "timestamp": DateTime.now().toIso8601String(),
      };

      await file.writeAsString('${jsonEncode(data)}\n', mode: FileMode.append);

      // Keep task history bounded to the most recent 100 entries
      final allLines = await file.readAsLines();
      final nonEmpty = allLines.where((l) => l.trim().isNotEmpty).toList();
      if (nonEmpty.length > 100) {
        final cutIndex = nonEmpty.length - 100;
        final evicted = nonEmpty.sublist(0, cutIndex);
        final trimmed = nonEmpty.sublist(cutIndex);
        await file.writeAsString('${trimmed.join('\n')}\n');

        if (!_skipSnapshotCleanupForTest) {
          final evictedRunIds = <String>[];
          for (final line in evicted) {
            try {
              final decoded = jsonDecode(line);
              if (decoded is Map && decoded['run_id'] != null) {
                evictedRunIds.add(decoded['run_id'].toString());
              }
            } catch (_) {}
          }
          if (evictedRunIds.isNotEmpty) {
            await TaskSnapshotService().deleteRuns(evictedRunIds);
          }
        }
      }
    } catch (e) {
      print('Failed to write task history: $e');
    }
  }

  /// Reads the entire task history file for previewing
  static Future<List<Map<String, dynamic>>> readHistory() async {
    try {
      final file = await _localFile;
      if (!await file.exists()) return [];

      final lines = await file.readAsLines();
      final entries = <Map<String, dynamic>>[];
      for (final line in lines) {
        if (line.trim().isEmpty) continue;
        try {
          final decoded = jsonDecode(line);
          if (decoded is Map) {
            entries.add(Map<String, dynamic>.from(decoded));
          }
        } catch (_) {}
      }
      return entries.reversed.toList(); // newest first
    } catch (e) {
      print('Failed to read task history: $e');
      return [];
    }
  }

  /// Clears the task history file and associated committed step snapshots.
  static Future<void> clearHistory() async {
    try {
      final file = await _localFile;
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      print('Failed to clear task history: $e');
    }
    if (!_skipSnapshotCleanupForTest) {
      await TaskSnapshotService().clearAll();
    }
  }

  /// Calculates analytics from task history
  static Future<Map<String, dynamic>> getAnalytics() async {
    final history = await readHistory();
    if (history.isEmpty) {
      return {
        'totalTasks': 0,
        'successRate': 0.0,
        'successCount': 0,
        'failedCount': 0,
      };
    }

    int successCount = 0;
    int failedCount = 0;

    for (final task in history) {
      if (task['status'] == 'Success') {
        successCount++;
      } else if (task['status'] == 'Failed' || task['status'] == 'Cancelled') {
        failedCount++;
      }
    }

    return {
      'totalTasks': history.length,
      'successRate': successCount / history.length,
      'successCount': successCount,
      'failedCount': failedCount,
    };
  }
}
