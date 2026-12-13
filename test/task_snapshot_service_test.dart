import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:private_agent/models/agent_persona.dart';
import 'package:private_agent/models/autonomous_routine.dart';
import 'package:private_agent/models/hitl_request.dart';
import 'package:private_agent/screens/task_history_screen.dart';
import 'package:private_agent/services/ai_service.dart';
import 'package:private_agent/services/app_launcher_service.dart';
import 'package:private_agent/services/custom_skill_service.dart';
import 'package:private_agent/services/hitl_settings_service.dart';
import 'package:private_agent/services/persona_memory_service.dart';
import 'package:private_agent/services/persona_service.dart';
import 'package:private_agent/services/routine_ledger_service.dart';
import 'package:private_agent/services/routine_service.dart';
import 'package:private_agent/services/screen_automation_service.dart';
import 'package:private_agent/services/shizuku_service.dart';
import 'package:private_agent/services/snapshot_settings_service.dart';
import 'package:private_agent/services/task_executor.dart';
import 'package:private_agent/services/task_history_logger.dart';
import 'package:private_agent/services/task_queue_service.dart';
import 'package:private_agent/services/task_snapshot_service.dart';

class _SnapshotStubAiService extends AiService {
  final Future<String> Function(String sys, String prompt, int idx) _responder;
  bool verboseTrace;
  int maxStepsOverride;
  int callCount = 0;

  _SnapshotStubAiService(
    String Function(String sys, String prompt, int idx) responder, {
    this.verboseTrace = false,
    this.maxStepsOverride = 10,
  }) : _responder = ((s, p, i) async => responder(s, p, i));

  @override
  bool get isConfigured => true;

  @override
  bool get enableVerbosePromptTrace => verboseTrace;

  @override
  int get maxSteps => maxStepsOverride;

  @override
  Future<AiResponse> sendTaskMessage(
    String systemPrompt,
    String prompt, {
    double? temperatureOverride,
    int? minMaxTokens,
  }) async {
    final idx = callCount++;
    final content = await _responder(systemPrompt, prompt, idx);
    return AiResponse(content, 100);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const accessibilityChannel = MethodChannel('com.privateagent/accessibility');
  const notificationsChannel =
      MethodChannel('dexterous.com/flutter/local_notifications');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  const permissionsChannel =
      MethodChannel('flutter.baseflow.com/permissions/methods');

  late Directory tempDir;
  late DateTime fakeNow;
  late List<String> methodCalls;
  late Map<String, dynamic> Function()? dumpMetaOverride;
  late Uint8List? Function()? thumbnailOverride;
  late bool Function(String text)? clickDetailedSuccessOverride;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tempDir = await Directory.systemTemp.createTemp('snapshot_service_test_');
    fakeNow = DateTime(2026, 6, 15, 12, 0);
    methodCalls = [];
    dumpMetaOverride = null;
    thumbnailOverride = () => Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9, 1, 2, 3]);
    clickDetailedSuccessOverride = null;

    SnapshotSettingsService().configureForTest(
      captureMode: SnapshotCaptureMode.off,
      skipDiskIo: false,
    );
    TaskSnapshotService().configureForTest(
      directoryProvider: () async => tempDir,
      clock: () => fakeNow,
      skipDiskIo: false,
    );
    TaskHistoryLogger.configureForTest(
      directoryProvider: () async => tempDir,
      skipSnapshotCleanup: false,
    );
    PersonaMemoryService().configureForTest(
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );
    CustomSkillService().configureForTest(
      initialSkills: const [],
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );
    PersonaService().configureForTest(
      initialPersonas: [
        AgentPersona(
          id: 'general_assistant',
          name: 'General Assistant',
          description: 'Default',
          assignedSkillIds: const [],
          isDefault: true,
        ),
      ],
      activePersonaId: 'general_assistant',
      isAutoPersonaMode: false,
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );
    RoutineService().configureForTest(
      initialRoutines: const [],
      directoryProvider: () async => tempDir,
      skipDiskIo: true,
    );
    TaskQueueService().configureForTest(
      startupDelayGenerator: () => Duration.zero,
    );
    await RoutineLedgerService().clearLedger();
    await HitlSettingsService().init(forceReload: true);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (_) async => tempDir.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, (_) async => true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionsChannel, (call) async {
      if (call.method == 'checkPermissionStatus') return 0;
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(accessibilityChannel, (MethodCall call) async {
      methodCalls.add(call.method);
      switch (call.method) {
        case 'isServiceRunning':
        case 'isScreenInteractive':
        case 'setKeepScreenOn':
        case 'setTaskKeepAwake':
        case 'setShowWhenLocked':
        case 'pressHome':
        case 'scroll':
        case 'swipe':
        case 'wakeScreen':
        case 'dismissKeyguard':
        case 'logToNative':
        case 'showToast':
        case 'clickByText':
        case 'typeText':
        case 'clickAt':
          return true;
        case 'isKeyguardLocked':
          return false;
        case 'getCurrentPackage':
          return 'com.example.target';
        case 'dumpScreen':
          return [
            {
              'text': 'Save Button',
              'contentDescription': '',
              'className': 'android.widget.Button',
              'isClickable': true,
              'isEditable': false,
              'isScrollable': false,
              'bounds': {'left': 100, 'top': 200, 'right': 300, 'bottom': 280},
              'index': 0,
              'depth': 1,
            },
          ];
        case 'dumpScreenWithMeta':
          if (dumpMetaOverride != null) return dumpMetaOverride!();
          return {
            'packageName': 'com.example.target',
            'visiblePackages': ['com.example.target'],
            'hasVisiblePasswordField': false,
            'nodes': [
              {
                'text': 'Save Button',
                'contentDescription': '',
                'className': 'android.widget.Button',
                'isClickable': true,
                'isEditable': false,
                'isScrollable': false,
                'bounds': {'left': 100, 'top': 200, 'right': 300, 'bottom': 280},
                'index': 0,
                'depth': 1,
              },
            ],
          };
        case 'takeThumbnailScreenshot':
          final bytes = thumbnailOverride?.call();
          if (bytes == null) return null;
          return {
            'bytes': bytes,
            'screen_width': 1080,
            'screen_height': 2400,
          };
        case 'clickByTextDetailed':
          final text = (call.arguments as Map?)?['text']?.toString() ?? '';
          final ok = clickDetailedSuccessOverride?.call(text) ?? true;
          return {
            'success': ok,
            'target_bounds': [100, 200, 300, 280],
            'clicked_bounds': [90, 190, 310, 290],
            'tap_x': 200.0,
            'tap_y': 240.0,
          };
        case 'typeTextDetailed':
          return {
            'success': true,
            'target_bounds': [50, 400, 950, 500],
            'clicked_bounds': [50, 400, 950, 500],
            'tap_x': 500.0,
            'tap_y': 450.0,
          };
        default:
          return null;
      }
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(accessibilityChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(notificationsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionsChannel, null);
    SnapshotSettingsService().configureForTest(
      captureMode: SnapshotCaptureMode.off,
      skipDiskIo: true,
    );
    TaskSnapshotService().configureForTest(skipDiskIo: true);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('SnapshotSettingsService', () {
    test('defaults to Off and clamps retention/maxMb + excluded packages', () async {
      final svc = SnapshotSettingsService();
      await svc.init(forceReload: true);
      expect(svc.captureMode, SnapshotCaptureMode.off);
      expect(svc.isEnabled, isFalse);
      expect(svc.retentionDays, 7);
      expect(svc.maxMb, 50);
      expect(svc.excludedPackages, isEmpty);

      await svc.saveSettings(
        captureMode: SnapshotCaptureMode.failuresAndHitl,
        retentionDays: 999,
        maxMb: 2,
        excludedPackages: ['com.bank.app', '  ', 'com.bank.app', 'com.auth'],
      );
      expect(svc.retentionDays, 90);
      expect(svc.maxMb, 10);
      expect(svc.excludedPackages, ['com.auth', 'com.bank.app']);
      expect(svc.isAnyPackageExcluded(['com.android.systemui', 'COM.BANK.APP']),
          isTrue);

      await svc.init(forceReload: true);
      expect(svc.captureMode, SnapshotCaptureMode.failuresAndHitl);
      expect(svc.retentionDays, 90);
      expect(svc.maxMb, 10);
    });
  });

  group('TaskSnapshotService ring buffer & lifecycle pruning', () {
    test('ring buffer holds max 3 frames, isolates runs, and clears stale step frame', () async {
      final svc = TaskSnapshotService();
      svc.registerActiveRun('r1');
      svc.registerActiveRun('r2');

      for (int s = 1; s <= 4; s++) {
        svc.bufferFrame(
          'r1',
          stepNumber: s,
          jpegBytes: Uint8List.fromList([s, s, s]),
          screenWidth: 1080,
          screenHeight: 2400,
        );
      }
      svc.bufferFrame(
        'r2',
        stepNumber: 1,
        jpegBytes: Uint8List.fromList([9, 9]),
        screenWidth: 1080,
        screenHeight: 2400,
      );

      final r1Buffered = svc.debugBufferedFramesForRun('r1');
      expect(r1Buffered.map((f) => f.stepNumber).toList(), [2, 3, 4]);
      expect(svc.debugBufferedFramesForRun('r2').length, 1);

      // Skipping step 5 ensures prior frame does not attach if step 4 cleared or skipped
      svc.clearCurrentStepFrame('r1', stepNumber: 4);
      expect(
        svc.debugBufferedFramesForRun('r1').map((f) => f.stepNumber).toList(),
        [2, 3],
      );

      svc.discardRun('r1');
      expect(svc.debugBufferedFramesForRun('r1'), isEmpty);
      expect(svc.debugBufferedFramesForRun('r2').length, 1);
    });

    test('prunes expired folders, enforces FIFO maxMb while protecting active run, and handles 100-entry rollover', () async {
      final svc = TaskSnapshotService();
      final bytes1kb = Uint8List.fromList(List.filled(2048, 7));

      // Write old folder (10 days old) + newer folders
      final oldDir = Directory('${tempDir.path}/task_snapshots/old_run');
      await oldDir.create(recursive: true);
      final oldFile = File('${oldDir.path}/step_1.jpg');
      await oldFile.writeAsBytes(bytes1kb, flush: true);
      await oldFile.setLastModified(fakeNow.subtract(const Duration(days: 10)));

      final activeDir = Directory('${tempDir.path}/task_snapshots/active_run');
      await activeDir.create(recursive: true);
      final activeFile = File('${activeDir.path}/step_1.jpg');
      await activeFile.writeAsBytes(bytes1kb, flush: true);
      await activeFile.setLastModified(fakeNow.subtract(const Duration(hours: 4)));
      svc.registerActiveRun('active_run');

      await svc.pruneByPolicy(retentionDays: 7, maxMb: 50);
      expect(await oldDir.exists(), isFalse);
      expect(await activeDir.exists(), isTrue);

      // Test 100-entry rollover cleanup in TaskHistoryLogger
      for (int i = 1; i <= 101; i++) {
        final runId = 'hist_run_$i';
        await svc.commitFrame(
          runId,
          BufferedStepSnapshot(
            stepNumber: 1,
            jpegBytes: Uint8List.fromList([1, 2, 3]),
            screenWidth: 1080,
            screenHeight: 2400,
            capturedAt: fakeNow,
          ),
        );
        await TaskHistoryLogger.logTask(
          'Goal $i',
          'Success',
          10,
          1,
          const [],
          runId: runId,
        );
      }
      expect(
        await Directory('${tempDir.path}/task_snapshots/hist_run_1').exists(),
        isFalse,
      );
      expect(
        await Directory('${tempDir.path}/task_snapshots/hist_run_101').exists(),
        isTrue,
      );

      await TaskHistoryLogger.clearHistory();
      expect(await Directory('${tempDir.path}/task_snapshots').exists(), isFalse);
    });
  });

  group('TaskExecutor strict Off & Visual capture policy', () {
    test('strict Off mode skips thumbnail IPC, detailed bounds, disk writes, and screen_dump_snapshot', () async {
      await SnapshotSettingsService().saveSettings(
        captureMode: SnapshotCaptureMode.off,
      );

      final ai = _SnapshotStubAiService(
        (sys, prompt, idx) {
          if (idx == 0) {
            return jsonEncode({
              'action': 'click_text',
              'params': {'text': 'Save Button'},
              'reasoning': 'Tap save',
              'is_complete': false,
            });
          }
          return jsonEncode({
            'action': 'done',
            'params': {},
            'reasoning': 'Completed',
            'is_complete': true,
            'final_response': 'Saved.',
          });
        },
        verboseTrace: true,
      );

      final executor = TaskExecutor(
        aiService: ai,
        screenService: ScreenAutomationService(),
        appLauncher: AppLauncherService(),
        shizukuService: ShizukuService(),
      );

      final out = await executor.executeTask('Tap save button');
      expect(out, 'Saved.');
      expect(methodCalls.contains('takeThumbnailScreenshot'), isFalse);
      expect(methodCalls.contains('dumpScreenWithMeta'), isFalse);
      expect(methodCalls.contains('clickByTextDetailed'), isFalse);
      expect(methodCalls.contains('clickByText'), isTrue);
      expect(await TaskSnapshotService().getDiskUsageBytes(), 0);

      final history = await TaskHistoryLogger.readHistory();
      expect(history, hasLength(1));
      final trace = (history.first['trace'] as List).cast<dynamic>();
      for (final entry in trace) {
        if (entry is Map) {
          expect(entry.containsKey('snapshot_path'), isFalse);
          expect(entry.containsKey('target_bounds'), isFalse);
          expect(entry.containsKey('tap_point'), isFalse);
          if (entry['debug'] is Map) {
            expect((entry['debug'] as Map).containsKey('screen_dump_snapshot'),
                isFalse);
          }
        }
      }
    });

    test('failures_and_hitl flushes last 3 wrong-tap frames on maxSteps failure with bounds & verbose snapshot', () async {
      await SnapshotSettingsService().saveSettings(
        captureMode: SnapshotCaptureMode.failuresAndHitl,
      );

      final ai = _SnapshotStubAiService(
        (sys, prompt, idx) => jsonEncode({
          'action': 'click_text',
          'params': {'text': 'Save Button'},
          'reasoning': 'Tap ${idx + 1}',
          'is_complete': false,
        }),
        verboseTrace: true,
        maxStepsOverride: 3,
      );

      final executor = TaskExecutor(
        aiService: ai,
        screenService: ScreenAutomationService(),
        appLauncher: AppLauncherService(),
        shizukuService: ShizukuService(),
      );

      await executor.executeTask('Keep clicking', runId: 'run_maxsteps_test');
      final history = await TaskHistoryLogger.readHistory();
      expect(history.first['run_id'], 'run_maxsteps_test');
      final steps = (history.first['trace'] as List)
          .whereType<Map>()
          .where((m) => m.containsKey('step'))
          .toList();
      expect(steps, hasLength(3));
      for (final s in steps) {
        expect(s['snapshot_path'], isNotNull);
        expect(s['screen_size'], [1080, 2400]);
        expect(s['target_bounds'], [100, 200, 300, 280]);
        expect(s['clicked_bounds'], [90, 190, 310, 290]);
        expect(s['tap_point'], [200.0, 240.0]);
        expect(s['screen_package'], 'com.example.target');
        expect((s['debug'] as Map)['screen_dump_snapshot'], isA<List>());
        final resolved = await TaskSnapshotService()
            .resolveSnapshotFile(s['snapshot_path'] as String);
        expect(resolved != null && resolved.existsSync(), isTrue);
      }
    });

    test('password field clears stale buffered frame before failure and multi-window excluded package suppresses capture', () async {
      await SnapshotSettingsService().saveSettings(
        captureMode: SnapshotCaptureMode.failuresAndHitl,
        excludedPackages: ['com.secret.bank'],
      );

      int stepCount = 0;
      dumpMetaOverride = () {
        stepCount++;
        if (stepCount == 1) {
          return {
            'packageName': 'com.example.target',
            'visiblePackages': ['com.example.target'],
            'hasVisiblePasswordField': false,
            'nodes': [
              {
                'text': 'Save Button',
                'className': 'android.widget.Button',
                'isClickable': true,
                'bounds': {'left': 10, 'top': 20, 'right': 90, 'bottom': 80},
              }
            ],
          };
        }
        return {
          'packageName': 'com.android.systemui',
          'visiblePackages': ['com.android.systemui', 'com.secret.bank'],
          'hasVisiblePasswordField': true,
          'nodes': const [],
        };
      };

      clickDetailedSuccessOverride = (t) => stepCount == 1;

      final ai = _SnapshotStubAiService(
        (sys, prompt, idx) => jsonEncode({
          'action': 'click_text',
          'params': {'text': 'Save Button'},
          'reasoning': 'Step',
          'is_complete': false,
        }),
        verboseTrace: true,
        maxStepsOverride: 2,
      );

      final executor = TaskExecutor(
        aiService: ai,
        screenService: ScreenAutomationService(),
        appLauncher: AppLauncherService(),
        shizukuService: ShizukuService(),
      );

      await executor.executeTask('Flow with password screen', runId: 'run_pwd');
      final history = await TaskHistoryLogger.readHistory();
      final steps = (history.first['trace'] as List)
          .whereType<Map>()
          .where((m) => m.containsKey('step'))
          .toList();
      expect(steps, hasLength(2));
      // Step 2 failed & flushes Step 1's pre-action frame, while Step 2 itself has ZERO frame/dump
      expect(steps[0]['snapshot_path'], isNotNull);
      expect(steps[1]['snapshot_path'], isNull);
      if (steps[1]['debug'] is Map) {
        expect((steps[1]['debug'] as Map).containsKey('screen_dump_snapshot'),
            isFalse);
      }
    });

    test('sensitive: true ask_human discards pre-action buffer and suppresses subsequent sensitiveValues steps', () async {
      await SnapshotSettingsService().saveSettings(
        captureMode: SnapshotCaptureMode.everyStep,
      );

      final ai = _SnapshotStubAiService(
        (sys, prompt, idx) {
          if (idx == 0) {
            return jsonEncode({
              'action': 'ask_human',
              'params': {
                'question': 'Enter secret PIN',
                'input_type': 'text',
                'sensitive': true,
              },
              'reasoning': 'Need PIN',
              'is_complete': false,
            });
          }
          if (idx == 1) {
            return jsonEncode({
              'action': 'type_text',
              'params': {'text': '9876'},
              'reasoning': 'Type PIN',
              'is_complete': false,
            });
          }
          return jsonEncode({
            'action': 'done',
            'params': {},
            'reasoning': 'Done',
            'is_complete': true,
            'final_response': 'Finished.',
          });
        },
        verboseTrace: true,
      );

      final executor = TaskExecutor(
        aiService: ai,
        screenService: ScreenAutomationService(),
        appLauncher: AppLauncherService(),
        shizukuService: ShizukuService(),
        onHumanInputRequired: (_) async => const HumanInputResponse(
          answered: true,
          value: '9876',
          channel: 'app',
        ),
      );

      await executor.executeTask('Verify PIN', runId: 'run_sensitive');
      expect(await TaskSnapshotService().getDiskUsageBytes(), 0);
      final history = await TaskHistoryLogger.readHistory();
      final steps = (history.first['trace'] as List)
          .whereType<Map>()
          .where((m) => m.containsKey('step'))
          .toList();
      for (final s in steps) {
        expect(s['snapshot_path'], isNull);
        if (s['debug'] is Map) {
          expect(
            (s['debug'] as Map).containsKey('screen_dump_snapshot'),
            isFalse,
          );
        }
      }
    });

    test('HitlSettingsService allowScreenshots=false suppresses non-sensitive ask_human commit under failures_and_hitl', () async {
      await HitlSettingsService().saveSettings(allowScreenshots: false);
      await SnapshotSettingsService().saveSettings(
        captureMode: SnapshotCaptureMode.failuresAndHitl,
      );

      final ai = _SnapshotStubAiService((sys, prompt, idx) {
        if (idx == 0) {
          return jsonEncode({
            'action': 'ask_human',
            'params': {'question': 'Proceed?', 'input_type': 'confirm'},
            'reasoning': 'Ask user',
            'is_complete': false,
          });
        }
        return jsonEncode({
          'action': 'done',
          'params': {},
          'reasoning': 'Done',
          'is_complete': true,
          'final_response': 'Approved',
        });
      });

      final executor = TaskExecutor(
        aiService: ai,
        screenService: ScreenAutomationService(),
        appLauncher: AppLauncherService(),
        shizukuService: ShizukuService(),
        onHumanInputRequired: (_) async => const HumanInputResponse(
          answered: true,
          approved: true,
          channel: 'app',
        ),
      );

      await executor.executeTask('Confirm action', runId: 'run_no_hitl_shot');
      expect(await TaskSnapshotService().getDiskUsageBytes(), 0);
      final history = await TaskHistoryLogger.readHistory();
      final askStep = (history.first['trace'] as List)
          .whereType<Map>()
          .firstWhere((m) => m['action'] == 'ask_human');
      expect(askStep['snapshot_path'], isNull);
    });

    test('null thumbnail (API < 30 / cooldown) & routine info entries handle gracefully without errors', () async {
      await SnapshotSettingsService().saveSettings(
        captureMode: SnapshotCaptureMode.failuresAndHitl,
      );
      thumbnailOverride = () => null;

      final ai = _SnapshotStubAiService((sys, prompt, idx) => jsonEncode({
            'action': 'done',
            'params': {},
            'reasoning': 'Done',
            'is_complete': true,
            'final_response': 'Done.',
          }));

      final executor = TaskExecutor(
        aiService: ai,
        screenService: ScreenAutomationService(),
        appLauncher: AppLauncherService(),
        shizukuService: ShizukuService(),
      );

      const routine = AutonomousRoutine(
        id: 'r_null_shot',
        name: 'Routine',
        description: 'Test',
        personaId: 'general_assistant',
        goalPrompt: 'Finish cleanly',
        successCriteria: 'Finished',
      );

      final res = await executor.executeAutonomousRoutine(routine);
      expect(res, 'Done.');
      expect(await TaskSnapshotService().getDiskUsageBytes(), 0);
    });
  });

  group('SnapshotBoundsOverlayPainter & StepSnapshotPreview UI', () {
    test('BoxFit.contain math scales and clamps physical bounds accurately', () {
      const container = Size(300, 400);
      const source = Size(1080, 2400); // ratio 9:20 = 0.45 -> fits height=400, width=180, left=60
      final dst = SnapshotBoundsOverlayPainter.computeContainRect(
        container,
        source,
      );
      expect(dst.width, closeTo(180.0, 0.01));
      expect(dst.height, closeTo(400.0, 0.01));
      expect(dst.left, closeTo(60.0, 0.01));

      // Out-of-bounds right=1500 should clamp to 1080 -> right=240
      final mappedRect = SnapshotBoundsOverlayPainter.mapBoundsToDst(
        const <double>[-20, 0, 1500, 1200],
        source,
        dst,
      )!;
      expect(mappedRect.left, closeTo(60.0, 0.01));
      expect(mappedRect.right, closeTo(240.0, 0.01));
      expect(mappedRect.bottom, closeTo(200.0, 0.01));

      final tap = SnapshotBoundsOverlayPainter.mapPointToDst(
        const Offset(540, 1200),
        source,
        dst,
      )!;
      expect(tap.dx, closeTo(150.0, 0.01));
      expect(tap.dy, closeTo(200.0, 0.01));
    });

    testWidgets('StepSnapshotPreview shows missing badge when pruned and toggles overlay for click_at', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: StepSnapshotPreview(
              traceItem: {
                'step': 1,
                'action': 'click_at',
                'snapshot_path': 'missing_run/step_1.jpg',
                'screen_size': [1080, 2400],
                'target_bounds': null,
                'tap_point': [540.0, 1200.0],
                'screen_package': 'com.example.app',
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Snapshot removed/expired'), findsOneWidget);
      expect(find.text('Overlay On'), findsOneWidget);
      await tester.tap(find.text('Overlay On'));
      await tester.pump();
      expect(find.text('Overlay Off'), findsOneWidget);
    });
  });
}
