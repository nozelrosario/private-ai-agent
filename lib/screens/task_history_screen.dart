import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import '../models/agent_persona.dart';
import '../models/custom_skill.dart';
import '../models/golden_test.dart';
import '../services/custom_skill_service.dart';
import '../services/golden_test_service.dart';
import '../services/in_app_hitl_service.dart';
import '../services/persona_service.dart';
import '../services/task_history_logger.dart';
import '../services/task_queue_service.dart';
import '../services/task_snapshot_service.dart';

class TaskHistoryScreen extends StatefulWidget {
  final int initialTabIndex;

  const TaskHistoryScreen({super.key, this.initialTabIndex = 0});

  @override
  State<TaskHistoryScreen> createState() => _TaskHistoryScreenState();
}

class _TaskHistoryScreenState extends State<TaskHistoryScreen> {
  List<Map<String, dynamic>> _history = [];
  Map<String, dynamic>? _analytics;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadHistory();
  }

  Future<void> _loadHistory() async {
    setState(() => _isLoading = true);
    final history = await TaskHistoryLogger.readHistory();
    final analytics = await TaskHistoryLogger.getAnalytics();
    if (!mounted) return;
    setState(() {
      _history = history;
      _analytics = analytics;
      _isLoading = false;
    });
  }

  Future<void> _clearHistory() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear Task History'),
        content: const Text(
          'Are you sure you want to delete all task history and saved visual snapshots?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clear', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirm == true) {
      await TaskHistoryLogger.clearHistory();
      await TaskSnapshotService().clearAll();
      _loadHistory();
    }
  }

  Color _getStatusColor(String status) {
    switch (status) {
      case 'Success':
        return Colors.green;
      case 'Failed':
        return Colors.red;
      case 'Cancelled':
        return Colors.orange;
      default:
        return Colors.grey;
    }
  }

  IconData _getStatusIcon(String status) {
    switch (status) {
      case 'Success':
        return Icons.check_circle;
      case 'Failed':
        return Icons.cancel;
      case 'Cancelled':
        return Icons.stop_circle;
      default:
        return Icons.info;
    }
  }

  ({String label, Color color, IconData icon}) _sourceMeta(
    QueuedTaskSource source,
  ) {
    switch (source) {
      case QueuedTaskSource.telegram:
        return (label: 'Telegram', color: Colors.blueAccent, icon: Icons.send_rounded);
      case QueuedTaskSource.routineScheduled:
        return (
          label: 'Scheduled Routine',
          color: Colors.deepPurpleAccent,
          icon: Icons.schedule_rounded,
        );
      case QueuedTaskSource.routineManual:
        return (
          label: 'Manual Routine',
          color: Colors.indigoAccent,
          icon: Icons.play_arrow_rounded,
        );
      case QueuedTaskSource.homeChat:
        return (label: 'App Chat', color: Colors.teal, icon: Icons.chat_bubble_outline_rounded);
      case QueuedTaskSource.overlay:
        return (label: 'Overlay', color: Colors.amber.shade700, icon: Icons.layers_rounded);
      case QueuedTaskSource.externalTrigger:
        return (label: 'External Trigger', color: Colors.cyan, icon: Icons.bolt_rounded);
    }
  }

  @override
  Widget build(BuildContext context) {
    final safeInitialTab = widget.initialTabIndex.clamp(0, 1);

    return DefaultTabController(
      length: 2,
      initialIndex: safeInitialTab,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Task History & Queue'),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh_rounded),
              tooltip: 'Refresh History',
              onPressed: _loadHistory,
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline_rounded),
              tooltip: 'Clear History',
              onPressed: _history.isEmpty ? null : _clearHistory,
            ),
          ],
          bottom: TabBar(
            tabs: [
              Tab(text: 'History (${_history.length})'),
              Tab(
                child: ValueListenableBuilder<TaskQueueSnapshot>(
                  valueListenable: TaskQueueService().snapshotNotifier,
                  builder: (context, snapshot, _) {
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text('Queue'),
                        if (snapshot.totalCount > 0) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.indigoAccent,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              '${snapshot.totalCount}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _buildHistoryTab(context),
            _buildQueueTab(context),
          ],
        ),
      ),
    );
  }

  Widget _buildQueueTab(BuildContext context) {
    return ValueListenableBuilder<TaskQueueSnapshot>(
      valueListenable: TaskQueueService().snapshotNotifier,
      builder: (context, snapshot, _) {
        if (!snapshot.hasAnyTasks) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.playlist_add_check_rounded,
                    size: 52,
                    color: Theme.of(context).colorScheme.onSurface.withOpacity(0.35),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'No active or queued tasks',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Tasks from App Chat, Telegram, and Routines run in FIFO order, yield while awaiting human input, and can be managed here.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: Theme.of(context).colorScheme.onSurface.withOpacity(0.65),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        final activeTask = snapshot.activeTask;
        final waitingTasks = snapshot.waitingTasks;
        final queuedTasks = snapshot.queuedTasks;

        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Row(
                children: [
                  Text(
                    '${activeTask != null ? 1 : 0} running · ${waitingTasks.length} waiting · ${queuedTasks.length} queued',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.onSurface.withOpacity(0.75),
                    ),
                  ),
                  const Spacer(),
                  if (snapshot.totalCount > 1 ||
                      queuedTasks.isNotEmpty ||
                      waitingTasks.isNotEmpty)
                    TextButton.icon(
                      onPressed: () {
                        final res = TaskQueueService().cancelAll();
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              'Stopped active task and cleared ${res.clearedQueuedCount} waiting/queued item(s).',
                            ),
                          ),
                        );
                      },
                      icon: const Icon(Icons.clear_all_rounded, size: 18, color: Colors.redAccent),
                      label: const Text(
                        'Stop All & Clear',
                        style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold),
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 20),
                children: [
                  if (activeTask != null) ...[
                    _buildQueueItemCard(
                      context,
                      task: activeTask,
                      isActive: true,
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (waitingTasks.isNotEmpty) ...[
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8, left: 2),
                      child: Text(
                        'WAITING FOR HUMAN INPUT (${waitingTasks.length})',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.8,
                          color: Colors.amber.shade700,
                        ),
                      ),
                    ),
                    for (final waitingTask in waitingTasks)
                      _buildWaitingTaskCard(context, task: waitingTask),
                    const SizedBox(height: 12),
                  ],
                  if (queuedTasks.isNotEmpty) ...[
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8, left: 2),
                      child: Text(
                        'QUEUED NEXT (${queuedTasks.length})',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.8,
                          color: Theme.of(context).colorScheme.onSurface.withOpacity(0.55),
                        ),
                      ),
                    ),
                    for (int i = 0; i < queuedTasks.length; i++)
                      _buildQueueItemCard(
                        context,
                        task: queuedTasks[i],
                        queuePosition: i + 1,
                        isActive: false,
                      ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildWaitingTaskCard(
    BuildContext context, {
    required QueuedTaskInfo task,
  }) {
    final meta = _sourceMeta(task.source);
    final isInApp = task.hitlOrigin == 'in_app';
    final remaining = task.expiresAt?.difference(DateTime.now());
    final String remainingText;
    if (remaining == null) {
      remainingText = 'active wait';
    } else if (remaining.isNegative) {
      remainingText = 'expiring soon';
    } else if (remaining.inMinutes >= 60) {
      remainingText =
          '${remaining.inHours}h ${remaining.inMinutes % 60}m left';
    } else if (remaining.inMinutes >= 1) {
      remainingText = '${remaining.inMinutes}m left';
    } else {
      remainingText = '${remaining.inSeconds.clamp(1, 59)}s left';
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: Colors.amber.withValues(alpha: 0.6),
          width: 1.4,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: Colors.amber.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    'WAITING REPLY',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      color: Colors.amber.shade800,
                      letterSpacing: 0.4,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: meta.color.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(meta.icon, size: 11, color: meta.color),
                      const SizedBox(width: 4),
                      Text(
                        isInApp ? 'In-App' : 'Telegram',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: meta.color,
                        ),
                      ),
                    ],
                  ),
                ),
                const Spacer(),
                Text(
                  remainingText,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.onSurface.withValues(
                          alpha: 0.65,
                        ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              task.title,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            if (task.hitlQuestion != null &&
                task.hitlQuestion!.trim().isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                task.hitlQuestion!.trim(),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.onSurface.withValues(
                        alpha: 0.78,
                      ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton.icon(
                  onPressed: () {
                    final cancelled = TaskQueueService().cancelWaitingTask(
                      task.id,
                    );
                    if (cancelled) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            'Cancelled waiting task "${task.title}".',
                          ),
                        ),
                      );
                    }
                  },
                  icon: const Icon(
                    Icons.cancel_outlined,
                    size: 16,
                    color: Colors.redAccent,
                  ),
                  label: const Text(
                    'Cancel',
                    style: TextStyle(
                      color: Colors.redAccent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (isInApp && task.checkpointId != null) ...[
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: () => InAppHitlService().showPendingPrompt(
                      task.checkpointId!,
                    ),
                    icon: const Icon(Icons.reply_rounded, size: 16),
                    label: const Text('Respond'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQueueItemCard(
    BuildContext context, {
    required QueuedTaskInfo task,
    required bool isActive,
    int? queuePosition,
  }) {
    final meta = _sourceMeta(task.source);
    final timeStr = DateFormat('h:mm:ss a').format(task.startedAt ?? task.enqueuedAt);

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: isActive
              ? Colors.indigoAccent.withOpacity(0.5)
              : Theme.of(context).colorScheme.onSurface.withOpacity(0.08),
          width: isActive ? 1.5 : 1,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 34,
              height: 34,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: (isActive ? Colors.indigoAccent : meta.color).withOpacity(0.14),
                shape: BoxShape.circle,
              ),
              child: isActive
                  ? const Icon(Icons.play_arrow_rounded, color: Colors.indigoAccent, size: 20)
                  : Text(
                      '#${queuePosition ?? 1}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: meta.color,
                      ),
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: (isActive ? Colors.indigoAccent : meta.color).withOpacity(0.14),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          isActive ? 'RUNNING' : 'QUEUED',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                            color: isActive ? Colors.indigoAccent : meta.color,
                            letterSpacing: 0.4,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: meta.color.withOpacity(0.1),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(meta.icon, size: 11, color: meta.color),
                            const SizedBox(width: 4),
                            Text(
                              meta.label,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: meta.color,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (task.priorityRank != null)
                        Container(
                          key: Key('queue_priority_badge_${task.id}'),
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            'Seq #${task.priorityRank! + 1}',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: Theme.of(context).brightness == Brightness.dark
                                  ? Colors.amber.shade300
                                  : Colors.amber.shade900,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    task.title,
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${isActive ? 'Started' : 'Queued'} at $timeStr · trigger: ${task.triggerType}',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Theme.of(context).colorScheme.onSurface.withOpacity(0.6),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            isActive
                ? TextButton.icon(
                    onPressed: () {
                      TaskQueueService().cancelCurrent();
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('Stopping "${task.title}"...')),
                      );
                    },
                    icon: const Icon(Icons.stop_circle_rounded, size: 18, color: Colors.redAccent),
                    label: const Text(
                      'Stop',
                      style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold),
                    ),
                  )
                : IconButton(
                    icon: const Icon(Icons.cancel_outlined, color: Colors.orangeAccent),
                    tooltip: 'Cancel queued task',
                    onPressed: () {
                      final removed = TaskQueueService().cancelQueuedTask(task.id);
                      if (removed) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Cancelled queued task "${task.title}".')),
                        );
                      }
                    },
                  ),
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryTab(BuildContext context) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_history.isEmpty) {
      return const Center(child: Text('No task history found.'));
    }

    return Column(
      children: [
        if (_analytics != null && _analytics!['totalTasks'] > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    _buildStatColumn('Total', _analytics!['totalTasks'].toString(), isDark: Theme.of(context).brightness == Brightness.dark),
                    _buildStatColumn('Success', _analytics!['successCount'].toString(), color: Colors.green, isDark: Theme.of(context).brightness == Brightness.dark),
                    _buildStatColumn('Failed', _analytics!['failedCount'].toString(), color: Colors.red, isDark: Theme.of(context).brightness == Brightness.dark),
                    _buildStatColumn('Rate', '${(_analytics!['successRate'] * 100).toStringAsFixed(1)}%', isDark: Theme.of(context).brightness == Brightness.dark),
                  ],
                ),
              ),
            ),
          ),
        Expanded(
          child: ListView.builder(
            itemCount: _history.length,
            padding: const EdgeInsets.all(16),
            itemBuilder: (context, index) {
              final task = _history[index];
              final date = DateTime.tryParse(task['timestamp'] ?? '');
              final dateStr = date != null
                  ? DateFormat('MMM d, y h:mm a').format(date)
                  : 'Unknown Date';
              final status = task['status'] as String? ?? 'Unknown';

              return Card(
                margin: const EdgeInsets.only(bottom: 16),
                child: ExpansionTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: _getStatusColor(status).withOpacity(0.12),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      _getStatusIcon(status),
                      color: _getStatusColor(status),
                      size: 24,
                    ),
                  ),
                  title: Text(
                    task['goal'] ?? 'Unknown Goal',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  subtitle: Padding(
                    padding: const EdgeInsets.only(top: 8.0),
                    child: Row(
                      children: [
                        Text(dateStr, style: const TextStyle(fontSize: 12)),
                        const Spacer(),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            '${task['total_tokens'] ?? 0} tokens',
                            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                  ),
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(16.0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                decoration: BoxDecoration(
                                  color: _getStatusColor(status).withOpacity(0.12),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: _getStatusColor(status).withOpacity(0.3)),
                                ),
                                child: Text(
                                  status.toUpperCase(),
                                  style: TextStyle(
                                    color: _getStatusColor(status),
                                    fontWeight: FontWeight.w800,
                                    fontSize: 10,
                                    letterSpacing: 0.5,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Text(
                                'Steps taken: ${task['steps_taken'] ?? 0}',
                                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          _buildRunSummaryChips(
                            context,
                            (task['trace'] as List<dynamic>?) ?? const [],
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  'Execution Trace (${((task['trace'] as List<dynamic>?) ?? []).length}):',
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                                ),
                              ),
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  minimumSize: Size.zero,
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                ),
                                icon: const Icon(Icons.copy_rounded, size: 13),
                                label: const Text('Copy Trace', style: TextStyle(fontSize: 11)),
                                onPressed: () {
                                  final traceJson = const JsonEncoder.withIndent('  ').convert(task['trace'] ?? []);
                                  Clipboard.setData(ClipboardData(text: traceJson));
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('Execution trace copied to clipboard!')),
                                  );
                                },
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          ...((task['trace'] as List<dynamic>?) ?? [])
                              .map((t) => _buildTraceItem(context, t, task: task)),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildTraceItem(
    BuildContext context,
    dynamic item, {
    Map<String, dynamic>? task,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (item is Map<String, dynamic> && item.containsKey('step')) {
      final stepNum = item['step'];
      final action = item['action'] as String? ?? 'action';
      final reasoning = (item['reasoning'] ?? item['intent'] ?? '') as String;
      final params = (item['params'] as Map<String, dynamic>?) ?? {};
      final result = (item['result'] ?? '') as String;
      final status = (item['status'] ?? 'success') as String;
      final isSuccess = status == 'success' || status == 'approved';
      final hasVisualMetadata = (item['snapshot_path'] is String &&
              (item['snapshot_path'] as String).isNotEmpty) ||
          item['target_bounds'] != null ||
          item['clicked_bounds'] != null ||
          item['tap_point'] != null;

      final Color statusColor = isSuccess ? Colors.green : Colors.red;
      final IconData actionIcon = _getActionIcon(action);

      return Container(
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF1E293B) : const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSuccess
                ? Colors.green.withOpacity(0.2)
                : Colors.red.withOpacity(0.25),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.primary.withOpacity(0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      'STEP $stepNum',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: Theme.of(context).colorScheme.primary,
                        letterSpacing: 0.5,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF334155) : const Color(0xFFE2E8F0),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(actionIcon, size: 12, color: isDark ? Colors.white70 : Colors.black87),
                        const SizedBox(width: 4),
                        Text(
                          action.replaceAll('_', ' ').toUpperCase(),
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: isDark ? Colors.white70 : Colors.black87,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: statusColor.withOpacity(0.12),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          isSuccess ? Icons.check_circle_outline : Icons.cancel_outlined,
                          size: 11,
                          color: statusColor,
                        ),
                        const SizedBox(width: 3),
                        Text(
                          status.toUpperCase(),
                          style: TextStyle(
                            fontSize: 9,
                            fontWeight: FontWeight.w800,
                            color: statusColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (reasoning.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primaryContainer.withOpacity(0.2),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('💡 ', style: TextStyle(fontSize: 12)),
                      Expanded(
                        child: Text(
                          reasoning,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: Theme.of(context).colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (params.isNotEmpty) ...[
                const SizedBox(height: 6),
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Text(
                    'Params: ${_formatParams(params)}',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.onSurface.withOpacity(0.7),
                    ),
                  ),
                ),
              ],
              if (result.isNotEmpty) ...[
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: Text(
                    'Outcome: $result',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: statusColor,
                    ),
                  ),
                ),
              ],
              if (hasVisualMetadata) ...[
                const SizedBox(height: 8),
                StepSnapshotPreview(traceItem: item),
              ],
              if (task != null) ...[
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.bookmark_add_outlined, size: 14),
                    label: const Text(
                      'Save Step as Golden Case',
                      style: TextStyle(fontSize: 11),
                    ),
                    onPressed: () => _openSaveGoldenCaseDialog(task, item),
                  ),
                ),
              ],
              if (item['debug'] is Map) ...[
                const SizedBox(height: 6),
                _buildStepDebugPanel(
                  context,
                  Map<String, dynamic>.from(item['debug'] as Map),
                ),
              ],
            ],
          ),
        ),
      );
    }

    final text = item is Map<String, dynamic>
        ? (item['info']?.toString() ?? jsonEncode(item))
        : item.toString();
    final infoDebug = item is Map && item['debug'] is Map
        ? Map<String, dynamic>.from(item['debug'] as Map)
        : null;
    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.info_outline, size: 14, color: Theme.of(context).colorScheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  text,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.onSurface.withOpacity(0.85),
                  ),
                ),
              ),
            ],
          ),
          if (infoDebug != null) ...[
            const SizedBox(height: 4),
            _buildStepDebugPanel(
              context,
              infoDebug,
              title: 'Inspect Router / Evaluator Diagnostics',
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRunSummaryChips(BuildContext context, List<dynamic> trace) {
    String? mode;
    String? personaName;
    String? matchedSkillName;
    String? matchSource;
    String? skillStatus;
    int? scopedCount;
    String? triggerType;
    bool? screenCompression;
    num? runDurationMs;
    num? totalLlmDurationMs;
    double stepLlmSumMs = 0;
    int stepLlmCount = 0;
    double maxStepLlmMs = 0;

    for (final entry in trace) {
      if (entry is! Map) continue;
      mode ??= entry['execution_mode']?.toString();
      personaName ??=
          entry['persona_name']?.toString() ?? entry['persona_id']?.toString();
      matchedSkillName ??= entry['matched_skill_name']?.toString();
      matchSource ??= entry['match_source']?.toString();
      skillStatus ??= entry['skill_match_status']?.toString();
      if (scopedCount == null && entry['scoped_skill_count'] is num) {
        scopedCount = (entry['scoped_skill_count'] as num).toInt();
      }
      triggerType ??= entry['trigger_type']?.toString();
      if (screenCompression == null && entry['screen_compression'] is bool) {
        screenCompression = entry['screen_compression'] as bool;
      }
      if (runDurationMs == null && entry['run_duration_ms'] is num) {
        runDurationMs = entry['run_duration_ms'] as num;
      }
      if (totalLlmDurationMs == null && entry['total_llm_duration_ms'] is num) {
        totalLlmDurationMs = entry['total_llm_duration_ms'] as num;
      }
      if (entry['debug'] is Map) {
        final d = entry['debug'] as Map;
        if (d['llm_duration_ms'] is num) {
          final ms = (d['llm_duration_ms'] as num).toDouble();
          stepLlmSumMs += ms;
          stepLlmCount++;
          if (ms > maxStepLlmMs) maxStepLlmMs = ms;
        }
      }
    }

    final chips = <Widget>[];
    if (mode != null) {
      final modeLabel = switch (mode) {
        'autonomous_routine' => 'Autonomous Routine',
        'sandbox_task' => 'Sandbox Eval',
        _ => 'Direct Task',
      };
      chips.add(_metaPill(context, modeLabel, Colors.indigo));
    }
    if (personaName != null && personaName.isNotEmpty) {
      chips.add(_metaPill(context, 'Persona: $personaName', Colors.teal));
    }
    if (matchedSkillName != null && matchedSkillName.isNotEmpty) {
      final srcSuffix = matchSource != null ? ' ($matchSource)' : '';
      chips.add(_metaPill(
        context,
        'Skill: $matchedSkillName$srcSuffix',
        Colors.green,
      ));
    } else if (skillStatus == 'no_scoped_skills') {
      chips.add(_metaPill(context, '0 Scoped Skills', Colors.grey));
    } else if (skillStatus == 'none') {
      chips.add(_metaPill(
        context,
        'No Skill Matched (${scopedCount ?? 0} checked)',
        Colors.orange,
      ));
    }
    if (triggerType != null && triggerType.isNotEmpty) {
      chips.add(_metaPill(context, 'Trigger: $triggerType', Colors.deepPurple));
    }
    if (screenCompression != null) {
      chips.add(_metaPill(
        context,
        screenCompression ? 'Screen: Compressed' : 'Screen: Full Tree',
        Colors.blueGrey,
      ));
    }
    if (runDurationMs != null && runDurationMs > 0) {
      chips.add(
        _metaPill(context, 'Run: ${_formatDurationMs(runDurationMs)}', Colors.blue),
      );
    }
    final effectiveLlmTotal =
        totalLlmDurationMs ?? (stepLlmCount > 0 ? stepLlmSumMs : null);
    if (effectiveLlmTotal != null &&
        (effectiveLlmTotal > 0 || stepLlmCount > 0)) {
      final detail = stepLlmCount > 0
          ? ' (avg ${_formatDurationMs(stepLlmSumMs / stepLlmCount)}, max ${_formatDurationMs(maxStepLlmMs)})'
          : '';
      chips.add(_metaPill(
        context,
        'LLM: ${_formatDurationMs(effectiveLlmTotal)}$detail',
        Colors.deepOrange,
      ));
    }

    if (chips.isEmpty) return const SizedBox.shrink();
    return Wrap(spacing: 6, runSpacing: 6, children: chips);
  }

  Widget _metaPill(BuildContext context, String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withOpacity(0.12),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withOpacity(0.28)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }

  Widget _buildStepDebugPanel(
    BuildContext context,
    Map<String, dynamic> debug, {
    String title = 'Prompt, Skill & Screen Diagnostics',
  }) {
    final sections = (debug['injected_sections'] is List)
        ? (debug['injected_sections'] as List).map((e) => e.toString()).toList()
        : const <String>[];
    final recipeDirective = debug['recipe_directive']?.toString() ?? '';
    final prompt = debug['prompt']?.toString() ?? '';
    final screenDump = debug['screen_dump']?.toString() ?? '';
    final rawResponse = debug['raw_response']?.toString() ?? '';
    final offeredSkills = (debug['offered_skills'] is List)
        ? (debug['offered_skills'] as List).map((e) => e.toString()).toList()
        : const <String>[];
    final rejectionReason = debug['rejection_reason']?.toString() ?? '';
    final extractedParams = debug['extracted_parameters'];
    final rawRouter = debug['raw_router_response'];
    final tokens = debug['tokens'];
    final llmDurationMs = debug['llm_duration_ms'];

    return Material(
      type: MaterialType.transparency,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: 4),
        childrenPadding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
        dense: true,
        visualDensity: VisualDensity.compact,
        title: Row(
          children: [
            Icon(
              Icons.bug_report_outlined,
              size: 14,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
            ),
            if (llmDurationMs is num) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.deepOrange.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  'LLM ${_formatDurationMs(llmDurationMs)}',
                  style: const TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: Colors.deepOrange,
                  ),
                ),
              ),
              const SizedBox(width: 6),
            ],
            if (tokens is num && tokens > 0)
              Text(
                '${tokens.toInt()} tok',
                style: TextStyle(
                  fontSize: 10,
                  color: Theme.of(context).colorScheme.onSurface.withOpacity(0.6),
                ),
              ),
          ],
        ),
        children: [
          if (sections.isNotEmpty) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: Wrap(
                spacing: 5,
                runSpacing: 4,
                children: sections
                    .map((s) => _metaPill(context, s, Colors.indigo))
                    .toList(),
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (offeredSkills.isNotEmpty)
            _buildDebugBlock(
              context,
              'SKILLS OFFERED TO ROUTER',
              offeredSkills.join(', '),
            ),
          if (rejectionReason.isNotEmpty)
            _buildDebugBlock(context, 'ROUTER NOTE', rejectionReason),
          if (extractedParams is Map && extractedParams.isNotEmpty)
            _buildDebugBlock(
              context,
              'EXTRACTED SKILL PARAMETERS',
              const JsonEncoder.withIndent('  ').convert(extractedParams),
            ),
          if (rawRouter != null)
            _buildDebugBlock(
              context,
              'RAW ROUTER OUTPUT',
              const JsonEncoder.withIndent('  ').convert(rawRouter),
            ),
          if (recipeDirective.isNotEmpty)
            _buildDebugBlock(context, 'SKILL RECIPE INJECTED', recipeDirective),
          if (prompt.isNotEmpty)
            _buildDebugBlock(context, 'PROMPT SENT TO LLM', prompt),
          if (screenDump.isNotEmpty)
            _buildDebugBlock(context, 'SCREEN DUMP', screenDump),
          if (debug['screen_dump_snapshot'] is List)
            _buildDebugBlock(
              context,
              'BOUNDED SCREEN DUMP SNAPSHOT (${(debug['screen_dump_snapshot'] as List).length} NODES)',
              const JsonEncoder.withIndent('  ')
                  .convert(debug['screen_dump_snapshot']),
            ),
          if (rawResponse.isNotEmpty)
            _buildDebugBlock(context, 'RAW LLM RESPONSE', rawResponse),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: const Icon(Icons.copy_rounded, size: 13),
              label: const Text('Copy Debug JSON', style: TextStyle(fontSize: 11)),
              onPressed: () {
                final formatted = const JsonEncoder.withIndent('  ').convert(debug);
                Clipboard.setData(ClipboardData(text: formatted));
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Step diagnostics copied to clipboard!')),
                );
              },
            ),
          ),
        ],
      ),
      ),
    );
  }

  static String _formatDurationMs(num ms) {
    final rounded = ms.round();
    if (rounded < 1000) return '${rounded}ms';
    if (rounded < 60000) return '${(rounded / 1000).toStringAsFixed(2)}s';
    final minutes = rounded ~/ 60000;
    final remSeconds = ((rounded % 60000) / 1000).toStringAsFixed(1);
    return '${minutes}m ${remSeconds}s';
  }

  Widget _buildDebugBlock(BuildContext context, String label, String content) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.5,
              color: Theme.of(context).colorScheme.onSurface.withOpacity(0.65),
            ),
          ),
          const SizedBox(height: 3),
          Container(
            constraints: const BoxConstraints(maxHeight: 180),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF0F172A) : const Color(0xFFF1F5F9),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: Theme.of(context).colorScheme.onSurface.withOpacity(0.1),
              ),
            ),
            child: SingleChildScrollView(
              child: Text(
                content,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 10.5,
                  color: Theme.of(context).colorScheme.onSurface.withOpacity(0.9),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  IconData _getActionIcon(String action) {
    switch (action) {
      case 'click_text':
      case 'click_at':
        return Icons.touch_app;
      case 'type_text':
        return Icons.keyboard;
      case 'press_enter':
        return Icons.keyboard_return;
      case 'scroll':
      case 'swipe':
        return Icons.swipe;
      case 'open_app':
        return Icons.open_in_new;
      case 'press_back':
        return Icons.arrow_back;
      case 'press_home':
        return Icons.home;
      case 'evaluator_check':
        return Icons.fact_check_outlined;
      case 'supervised_checkpoint':
        return Icons.security;
      case 'ask_human':
        return Icons.help_outline_rounded;
      case 'notify_user':
        return Icons.notifications_active_outlined;
      case 'done':
        return Icons.check_circle_outline;
      default:
        return Icons.play_arrow;
    }
  }

  String _formatParams(Map<String, dynamic> params) {
    if (params.containsKey('text')) return 'text: "${params['text']}"';
    if (params.containsKey('app_name')) return 'app: "${params['app_name']}"';
    if (params.containsKey('direction')) return 'direction: ${params['direction']}';
    return params.toString();
  }

  Widget _buildStatColumn(String label, String value, {Color? color, required bool isDark}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1E293B) : const Color(0xFFF1F5F9),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: Theme.of(context).colorScheme.onSurface.withOpacity(0.06),
        ),
      ),
      child: Column(
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w900,
              color: color ?? (isDark ? Colors.white : const Color(0xFF1E293B)),
            ),
          ),
          const SizedBox(height: 4),
          Text(
            label.toUpperCase(),
            style: TextStyle(
              fontSize: 9,
              fontWeight: FontWeight.w800,
              color: isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B),
              letterSpacing: 0.5,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openSaveGoldenCaseDialog(
    Map<String, dynamic> task,
    Map<String, dynamic> stepItem,
  ) async {
    await CustomSkillService().init();
    await PersonaService().init();
    await GoldenTestService().init();
    if (!mounted) return;

    final skills = CustomSkillService().getAllSkills(includeDrafts: true);
    final personas = PersonaService().getAllPersonas(includeDrafts: true);

    String? detectedSkillId;
    String? detectedPersonaId;
    final debugMap = stepItem['debug'] is Map
        ? Map<String, dynamic>.from(stepItem['debug'] as Map)
        : const <String, dynamic>{};
    detectedSkillId ??= debugMap['matched_skill_id']?.toString();
    detectedPersonaId ??= debugMap['persona_id']?.toString();

    final traceList = task['trace'] is List ? task['trace'] as List : const [];
    for (final entry in traceList) {
      if (entry is! Map) continue;
      detectedSkillId ??= entry['matched_skill_id']?.toString();
      detectedPersonaId ??= entry['persona_id']?.toString();
    }

    GoldenTargetType targetType = detectedSkillId != null
        ? GoldenTargetType.skill
        : GoldenTargetType.persona;

    String? initialSkillTarget = detectedSkillId;
    if (initialSkillTarget != null &&
        skills.every((s) => (s.draftOfSkillId ?? s.id) != initialSkillTarget)) {
      initialSkillTarget = null;
    }
    initialSkillTarget ??= skills.isNotEmpty
        ? (skills.first.draftOfSkillId ?? skills.first.id)
        : null;

    String? initialPersonaTarget = detectedPersonaId;
    if (initialPersonaTarget != null &&
        personas.every(
            (p) => (p.draftOfPersonaId ?? p.id) != initialPersonaTarget)) {
      initialPersonaTarget = null;
    }
    initialPersonaTarget ??= personas.isNotEmpty
        ? (personas.first.draftOfPersonaId ?? personas.first.id)
        : null;

    if (initialSkillTarget == null && initialPersonaTarget == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No skills or personas available to attach a test case.'),
        ),
      );
      return;
    }
    if (initialSkillTarget == null) {
      targetType = GoldenTargetType.persona;
    }

    final rawNodes = debugMap['screen_dump_snapshot'] is List
        ? GoldenTestCase.sanitizeScreenNodes(
            debugMap['screen_dump_snapshot'] as List,
          )
        : const <Map<String, dynamic>>[];
    final hasCapturedNodes = rawNodes.isNotEmpty;

    final stepNumVal = (stepItem['step'] as num?)?.toInt();
    final stepAction = (stepItem['action'] ?? '').toString();
    final stepPkg = (stepItem['screen_package'] ?? '').toString();
    final goalStr = (task['goal'] ?? '').toString();

    final priorHistory = <Map<String, dynamic>>[];
    String? prevActionResult;
    if (stepNumVal != null) {
      for (final entry in traceList) {
        if (entry is! Map) continue;
        final n = (entry['step'] as num?)?.toInt();
        if (n == null || n >= stepNumVal) continue;
        priorHistory.add({
          'step': n,
          'action': entry['action']?.toString() ?? '',
          'status': entry['status']?.toString() ?? '',
        });
        prevActionResult = entry['result']?.toString();
      }
    }

    final initialParamsMap = <String, String>{};
    if (stepItem['params'] is Map) {
      (stepItem['params'] as Map).forEach((k, v) {
        if (v != null && v.toString().isNotEmpty) {
          initialParamsMap[k.toString()] = v.toString();
        }
      });
    }

    final nameController = TextEditingController(
      text: 'Step ${stepNumVal ?? ''} · ${stepAction.isNotEmpty ? stepAction : 'Case'}',
    );
    final promptController = TextEditingController(text: goalStr);
    final pkgController = TextEditingController(text: stepPkg);
    final actionController = TextEditingController(text: stepAction);
    final paramsController = TextEditingController(
      text: initialParamsMap.isNotEmpty
          ? const JsonEncoder.withIndent('  ').convert(initialParamsMap)
          : '{}',
    );
    final nodesController = TextEditingController(
      text: hasCapturedNodes
          ? const JsonEncoder.withIndent('  ').convert(rawNodes)
          : '[]',
    );

    String? selectedTargetId = targetType == GoldenTargetType.skill
        ? initialSkillTarget
        : initialPersonaTarget;
    String? formError;

    // Deduplicate canonical target IDs for dropdowns
    final skillTargets = <String, CustomSkill>{};
    for (final s in skills) {
      final canonical = s.draftOfSkillId ?? s.id;
      skillTargets.putIfAbsent(canonical, () => s);
    }
    final personaTargets = <String, AgentPersona>{};
    for (final p in personas) {
      final canonical = p.draftOfPersonaId ?? p.id;
      personaTargets.putIfAbsent(canonical, () => p);
    }

    await showDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setModalState) => AlertDialog(
          title: const Text('Save Step as Golden Case'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!hasCapturedNodes)
                    Container(
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.amber.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: Colors.amber.withValues(alpha: 0.4),
                        ),
                      ),
                      child: const Text(
                        'Verbose prompt tracing was off or no bounded node dump was saved for this step. You can paste/edit mock screen nodes manually below.',
                        style: TextStyle(fontSize: 11),
                      ),
                    ),
                  SegmentedButton<GoldenTargetType>(
                    segments: const [
                      ButtonSegment(
                        value: GoldenTargetType.skill,
                        label: Text('Skill'),
                      ),
                      ButtonSegment(
                        value: GoldenTargetType.persona,
                        label: Text('Persona'),
                      ),
                    ],
                    selected: {targetType},
                    onSelectionChanged: (next) {
                      setModalState(() {
                        targetType = next.first;
                        selectedTargetId = targetType == GoldenTargetType.skill
                            ? (initialSkillTarget ??
                                (skillTargets.isNotEmpty
                                    ? skillTargets.keys.first
                                    : null))
                            : (initialPersonaTarget ??
                                (personaTargets.isNotEmpty
                                    ? personaTargets.keys.first
                                    : null));
                      });
                    },
                  ),
                  const SizedBox(height: 10),
                  if (targetType == GoldenTargetType.skill &&
                      skillTargets.isNotEmpty)
                    DropdownButtonFormField<String>(
                      initialValue: skillTargets.containsKey(selectedTargetId)
                          ? selectedTargetId
                          : skillTargets.keys.first,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'Target Skill',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: skillTargets.entries
                          .map((e) => DropdownMenuItem(
                                value: e.key,
                                child: Text(e.value.name),
                              ))
                          .toList(),
                      onChanged: (val) =>
                          setModalState(() => selectedTargetId = val),
                    )
                  else if (personaTargets.isNotEmpty)
                    DropdownButtonFormField<String>(
                      initialValue: personaTargets.containsKey(selectedTargetId)
                          ? selectedTargetId
                          : personaTargets.keys.first,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'Target Persona',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: personaTargets.entries
                          .map((e) => DropdownMenuItem(
                                value: e.key,
                                child: Text(e.value.name),
                              ))
                          .toList(),
                      onChanged: (val) =>
                          setModalState(() => selectedTargetId = val),
                    ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: nameController,
                    decoration: const InputDecoration(
                      labelText: 'Case Name',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: promptController,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: 'User Prompt / Goal',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: pkgController,
                    decoration: const InputDecoration(
                      labelText: 'Mock Screen Package',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: actionController,
                    decoration: const InputDecoration(
                      labelText: 'Expected Action (e.g., click_text, done)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: paramsController,
                    maxLines: 3,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Expected Params Contains (JSON object)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: nodesController,
                    maxLines: 5,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                    ),
                    decoration: const InputDecoration(
                      labelText: 'Mock Screen Nodes (JSON array)',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  if (formError != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      formError!,
                      style: const TextStyle(color: Colors.red, fontSize: 11),
                    ),
                  ],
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
                final tid = selectedTargetId?.trim() ?? '';
                if (tid.isEmpty) {
                  setModalState(() => formError = 'Select a target.');
                  return;
                }
                List<Map<String, dynamic>> parsedNodes = const [];
                try {
                  final decoded = jsonDecode(nodesController.text.trim());
                  if (decoded is! List) {
                    setModalState(
                      () => formError = 'Mock Screen Nodes must be a JSON array.',
                    );
                    return;
                  }
                  parsedNodes = GoldenTestCase.sanitizeScreenNodes(decoded);
                } catch (_) {
                  setModalState(
                    () => formError = 'Invalid JSON in Mock Screen Nodes.',
                  );
                  return;
                }

                final parsedExpectedParams = <String, String>{};
                try {
                  final rawParams = paramsController.text.trim();
                  if (rawParams.isNotEmpty) {
                    final decoded = jsonDecode(rawParams);
                    if (decoded is! Map) {
                      setModalState(
                        () => formError = 'Expected Params must be a JSON object.',
                      );
                      return;
                    }
                    decoded.forEach((k, v) {
                      if (v != null && v.toString().isNotEmpty) {
                        parsedExpectedParams[k.toString()] = v.toString();
                      }
                    });
                  }
                } catch (_) {
                  setModalState(
                    () => formError = 'Invalid JSON in Expected Params.',
                  );
                  return;
                }

                final testCase = GoldenTestCase(
                  id: 'golden_${DateTime.now().microsecondsSinceEpoch}',
                  targetType: targetType,
                  targetId: tid,
                  name: nameController.text.trim().isEmpty
                      ? 'Captured Step Case'
                      : nameController.text.trim(),
                  userPrompt: promptController.text.trim(),
                  mockScreenPackage: pkgController.text.trim(),
                  mockScreenNodes: parsedNodes,
                  priorActionHistory:
                      priorHistory.isNotEmpty ? priorHistory : null,
                  previousActionResult: prevActionResult,
                  expectedSkillId:
                      targetType == GoldenTargetType.skill ? tid : null,
                  expectedParamsContains: parsedExpectedParams,
                  expectedAction: actionController.text.trim().isNotEmpty
                      ? actionController.text.trim()
                      : null,
                  createdAt: DateTime.now(),
                );
                await GoldenTestService().saveCase(testCase);
                if (!dialogCtx.mounted) return;
                Navigator.pop(dialogCtx);
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('Saved golden test case "${testCase.name}".'),
                  ),
                );
              },
              child: const Text('Save Case'),
            ),
          ],
        ),
      ),
    );
    nameController.dispose();
    promptController.dispose();
    pkgController.dispose();
    actionController.dispose();
    paramsController.dispose();
    nodesController.dispose();
  }
}

/// Interactive step thumbnail preview with toggleable vector bounds overlay and tap-to-zoom.
class StepSnapshotPreview extends StatefulWidget {
  final Map<String, dynamic> traceItem;

  const StepSnapshotPreview({
    super.key,
    required this.traceItem,
  });

  @override
  State<StepSnapshotPreview> createState() => _StepSnapshotPreviewState();
}

class _StepSnapshotPreviewState extends State<StepSnapshotPreview> {
  bool _showOverlay = true;
  late Future<File?> _fileFuture;

  @override
  void initState() {
    super.initState();
    _fileFuture = TaskSnapshotService().resolveSnapshotFile(
      widget.traceItem['snapshot_path'] as String?,
    );
  }

  @override
  void didUpdateWidget(covariant StepSnapshotPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.traceItem['snapshot_path'] !=
        widget.traceItem['snapshot_path']) {
      _fileFuture = TaskSnapshotService().resolveSnapshotFile(
        widget.traceItem['snapshot_path'] as String?,
      );
    }
  }

  Size? _parseScreenSize() {
    final raw = widget.traceItem['screen_size'];
    if (raw is List && raw.length >= 2) {
      final w = (raw[0] as num?)?.toDouble() ?? 0;
      final h = (raw[1] as num?)?.toDouble() ?? 0;
      if (w > 0 && h > 0) return Size(w, h);
    }
    return null;
  }

  List<double>? _parseRectList(dynamic raw) {
    if (raw is List && raw.length == 4) {
      return raw.map((e) => (e as num?)?.toDouble() ?? 0.0).toList();
    }
    return null;
  }

  Offset? _parseTapPoint(dynamic raw) {
    if (raw is List && raw.length >= 2) {
      final x = (raw[0] as num?)?.toDouble();
      final y = (raw[1] as num?)?.toDouble();
      if (x != null && y != null) return Offset(x, y);
    }
    return null;
  }

  void _openZoomDialog(File file) {
    final screenSize = _parseScreenSize();
    final targetBounds = _parseRectList(widget.traceItem['target_bounds']);
    final clickedBounds = _parseRectList(widget.traceItem['clicked_bounds']);
    final tapPoint = _parseTapPoint(widget.traceItem['tap_point']);
    bool zoomOverlay = _showOverlay;

    showDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setZoomState) => Dialog(
          insetPadding: const EdgeInsets.all(14),
          backgroundColor: const Color(0xFF0B1120),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.traceItem['screen_package']?.toString() ??
                            'Step ${widget.traceItem['step'] ?? ''} Snapshot',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () =>
                          setZoomState(() => zoomOverlay = !zoomOverlay),
                      icon: Icon(
                        zoomOverlay ? Icons.layers : Icons.layers_clear,
                        size: 15,
                        color: Colors.white,
                      ),
                      label: Text(
                        zoomOverlay ? 'Overlay On' : 'Overlay Off',
                        style: const TextStyle(color: Colors.white, fontSize: 11),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white),
                      onPressed: () => Navigator.pop(dialogCtx),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: AspectRatio(
                  aspectRatio: screenSize != null
                      ? screenSize.width / screenSize.height
                      : 9 / 16,
                  child: InteractiveViewer(
                    minScale: 1.0,
                    maxScale: 5.0,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Image.file(file, fit: BoxFit.contain),
                        if (zoomOverlay && screenSize != null)
                          CustomPaint(
                            painter: SnapshotBoundsOverlayPainter(
                              sourceScreenSize: screenSize,
                              targetBounds: targetBounds,
                              clickedBounds: clickedBounds,
                              tapPoint: tapPoint,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final screenPkg = widget.traceItem['screen_package']?.toString();
    final snapshotPath = widget.traceItem['snapshot_path'] as String?;
    final screenSize = _parseScreenSize();
    final targetBounds = _parseRectList(widget.traceItem['target_bounds']);
    final clickedBounds = _parseRectList(widget.traceItem['clicked_bounds']);
    final tapPoint = _parseTapPoint(widget.traceItem['tap_point']);

    return FutureBuilder<File?>(
      future: _fileFuture,
      builder: (context, snapshot) {
        final file = snapshot.data;
        final hasFile = file != null && file.existsSync();
        final isMissing = snapshotPath != null &&
            snapshotPath.isNotEmpty &&
            snapshot.connectionState == ConnectionState.done &&
            !hasFile;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (screenPkg != null && screenPkg.isNotEmpty)
                  Expanded(
                    child: Text(
                      screenPkg,
                      style: TextStyle(
                        fontSize: 10,
                        fontFamily: 'monospace',
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withValues(alpha: 0.65),
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  )
                else
                  const Spacer(),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(
                    _showOverlay ? Icons.layers : Icons.layers_clear,
                    size: 13,
                  ),
                  label: Text(
                    _showOverlay ? 'Overlay On' : 'Overlay Off',
                    style: const TextStyle(fontSize: 10.5),
                  ),
                  onPressed: () => setState(() => _showOverlay = !_showOverlay),
                ),
              ],
            ),
            const SizedBox(height: 4),
            if (hasFile)
              GestureDetector(
                onTap: () => _openZoomDialog(file),
                child: Container(
                  height: 170,
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: const Color(0xFF0F172A),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.12),
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.file(file, fit: BoxFit.contain),
                      if (_showOverlay && screenSize != null)
                        CustomPaint(
                          painter: SnapshotBoundsOverlayPainter(
                            sourceScreenSize: screenSize,
                            targetBounds: targetBounds,
                            clickedBounds: clickedBounds,
                            tapPoint: tapPoint,
                          ),
                        ),
                      Positioned(
                        right: 6,
                        bottom: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.zoom_in, size: 12, color: Colors.white),
                              SizedBox(width: 3),
                              Text(
                                'Zoom',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 9.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else if (isMissing)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: Theme.of(context)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: 0.12),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.hide_image_outlined,
                      size: 14,
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.55),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Snapshot removed/expired',
                      style: TextStyle(
                        fontSize: 11,
                        fontStyle: FontStyle.italic,
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withValues(alpha: 0.65),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Vector overlay painter aligning matched node rects and tap points under [BoxFit.contain].
class SnapshotBoundsOverlayPainter extends CustomPainter {
  final Size sourceScreenSize;
  final List<double>? targetBounds;
  final List<double>? clickedBounds;
  final Offset? tapPoint;

  const SnapshotBoundsOverlayPainter({
    required this.sourceScreenSize,
    this.targetBounds,
    this.clickedBounds,
    this.tapPoint,
  });

  /// Computes rendered sub-rectangle for [sourceSize] inside [containerSize] with [BoxFit.contain].
  static Rect computeContainRect(Size containerSize, Size sourceSize) {
    if (containerSize.isEmpty || sourceSize.isEmpty) return Rect.zero;
    final fitted = applyBoxFit(BoxFit.contain, sourceSize, containerSize);
    return Alignment.center.inscribe(fitted.destination, Offset.zero & containerSize);
  }

  /// Clamps physical screen bounds `[l, t, r, b]` and maps into [dstRect] coordinates.
  static Rect? mapBoundsToDst(
    List<double>? bounds,
    Size sourceSize,
    Rect dstRect,
  ) {
    if (bounds == null ||
        bounds.length != 4 ||
        sourceSize.isEmpty ||
        dstRect.isEmpty) {
      return null;
    }
    final l = bounds[0].clamp(0.0, sourceSize.width);
    final t = bounds[1].clamp(0.0, sourceSize.height);
    final r = bounds[2].clamp(0.0, sourceSize.width);
    final b = bounds[3].clamp(0.0, sourceSize.height);
    final left = math.min(l, r);
    final right = math.max(l, r);
    final top = math.min(t, b);
    final bottom = math.max(t, b);
    final scaleX = dstRect.width / sourceSize.width;
    final scaleY = dstRect.height / sourceSize.height;
    return Rect.fromLTRB(
      dstRect.left + left * scaleX,
      dstRect.top + top * scaleY,
      dstRect.left + right * scaleX,
      dstRect.top + bottom * scaleY,
    );
  }

  /// Clamps a physical coordinate [point] into [sourceSize] and maps into [dstRect].
  static Offset? mapPointToDst(
    Offset? point,
    Size sourceSize,
    Rect dstRect,
  ) {
    if (point == null || sourceSize.isEmpty || dstRect.isEmpty) return null;
    final cx = point.dx.clamp(0.0, sourceSize.width);
    final cy = point.dy.clamp(0.0, sourceSize.height);
    return Offset(
      dstRect.left + cx * (dstRect.width / sourceSize.width),
      dstRect.top + cy * (dstRect.height / sourceSize.height),
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final dst = computeContainRect(size, sourceScreenSize);
    if (dst.isEmpty) return;

    final mappedClicked = mapBoundsToDst(clickedBounds, sourceScreenSize, dst);
    final mappedTarget = mapBoundsToDst(targetBounds, sourceScreenSize, dst);

    if (mappedClicked != null && mappedClicked != mappedTarget) {
      final clickedPaint = Paint()
        ..color = Colors.cyanAccent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0;
      canvas.drawRect(mappedClicked, clickedPaint);
    }

    if (mappedTarget != null) {
      final fillPaint = Paint()
        ..color = Colors.amber.withValues(alpha: 0.14)
        ..style = PaintingStyle.fill;
      final strokePaint = Paint()
        ..color = Colors.amber.shade600
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0;
      canvas.drawRect(mappedTarget, fillPaint);
      canvas.drawRect(mappedTarget, strokePaint);
    }

    final mappedTap = mapPointToDst(tapPoint, sourceScreenSize, dst);
    if (mappedTap != null) {
      final outerRing = Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.0;
      final innerRing = Paint()
        ..color = Colors.redAccent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8;
      canvas.drawCircle(mappedTap, 7, outerRing);
      canvas.drawCircle(mappedTap, 7, innerRing);
      canvas.drawLine(
        Offset(mappedTap.dx - 11, mappedTap.dy),
        Offset(mappedTap.dx + 11, mappedTap.dy),
        innerRing,
      );
      canvas.drawLine(
        Offset(mappedTap.dx, mappedTap.dy - 11),
        Offset(mappedTap.dx, mappedTap.dy + 11),
        innerRing,
      );
    }
  }

  @override
  bool shouldRepaint(covariant SnapshotBoundsOverlayPainter oldDelegate) {
    return oldDelegate.sourceScreenSize != sourceScreenSize ||
        oldDelegate.targetBounds != targetBounds ||
        oldDelegate.clickedBounds != clickedBounds ||
        oldDelegate.tapPoint != tapPoint;
  }
}
