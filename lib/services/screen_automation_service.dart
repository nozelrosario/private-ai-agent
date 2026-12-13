import 'dart:async';
import 'dart:developer' as developer;
import 'dart:typed_data';
import 'package:flutter/services.dart';
import '../config/flavor_config.dart';
import 'task_prompt_builder.dart';
import 'trigger_registry.dart';

/// Structured accessibility snapshot returned from a single screen-read pass.
class ScreenSnapshot {
  final List<Map<String, dynamic>> nodes;
  final String? packageName;
  final List<String> visiblePackages;
  final bool hasVisiblePasswordField;
  final String formattedText;

  const ScreenSnapshot({
    required this.nodes,
    this.packageName,
    this.visiblePackages = const [],
    this.hasVisiblePasswordField = false,
    required this.formattedText,
  });
}

/// Downscaled JPEG thumbnail bytes plus pre-downscale physical screen pixels.
class ThumbnailCapture {
  final Uint8List bytes;
  final int screenWidth;
  final int screenHeight;

  const ThumbnailCapture({
    required this.bytes,
    required this.screenWidth,
    required this.screenHeight,
  });
}

/// Detailed UI action result carrying optional matched/clicked bounds and tap point.
class DetailedActionResult {
  final bool success;
  final List<int>? targetBounds;
  final List<int>? clickedBounds;
  final double? tapX;
  final double? tapY;

  const DetailedActionResult({
    required this.success,
    this.targetBounds,
    this.clickedBounds,
    this.tapX,
    this.tapY,
  });
}

/// Runtime application version and package identity resolved from Android.
class AppVersionInfo {
  static const String defaultVersionName = '1.2.0';
  static const String defaultBuildNumber = '2034';

  final String versionName;
  final String buildNumber;
  final String packageName;

  const AppVersionInfo({
    required this.versionName,
    required this.buildNumber,
    required this.packageName,
  });

  factory AppVersionInfo.fallback() => AppVersionInfo(
        versionName: defaultVersionName,
        buildNumber: defaultBuildNumber,
        packageName: FlavorConfig.packageName,
      );

  String get formattedVersion =>
      buildNumber.isNotEmpty ? 'v$versionName ($buildNumber)' : 'v$versionName';
}

/// Dart bridge to the native AccessibilityService.
/// Provides screen reading, UI element interaction, and gesture control.
class ScreenAutomationService {
  static const _channel = MethodChannel('com.privateagent/accessibility');
  static const _channelTimeout = Duration(seconds: 3);

  static Future<T?> _invoke<T>(String method, [Map<String, Object?>? arguments]) {
    return _channel
        .invokeMethod<T>(method, arguments)
        .timeout(_channelTimeout, onTimeout: () {
      throw TimeoutException(
        'Accessibility channel did not reply to $method within '
        '${_channelTimeout.inSeconds}s',
      );
    });
  }

  /// Verifies that this Flutter engine owns a responsive native channel.
  Future<bool> waitUntilReady() async {
    try {
      return await _invoke<bool>('ping') ?? false;
    } catch (e) {
      developer.log('Accessibility channel readiness check failed: $e',
          name: 'PrivateAgent');
      return false;
    }
  }

  /// Log a message to Android's native Log system
  static Future<void> logToNative(String message) async {
    try {
      await _invoke<bool>('logToNative', {'message': message});
    } catch (_) {}
  }

  /// Check if the accessibility service is running
  Future<bool> isServiceRunning() async {
    await logToNative("[ScreenAutomationService] isServiceRunning() CALLED");
    try {
      await logToNative("[ScreenAutomationService] invoking method isServiceRunning...");
      final result = await _invoke<bool>('isServiceRunning') ?? false;
      await logToNative("[ScreenAutomationService] isServiceRunning result = $result");
      return result;
    } catch (e) {
      await logToNative("[ScreenAutomationService] isServiceRunning ERROR = $e");
      return false;
    }
  }

  /// Open Android accessibility settings so user can enable the service
  Future<void> openAccessibilitySettings() async {
    await _channel.invokeMethod('openAccessibilitySettings');
  }

  /// Dump the current screen — returns a list of UI elements
  /// Each element has: text, contentDescription, className, isClickable,
  /// isEditable, isScrollable, bounds, index, depth
  Future<List<Map<String, dynamic>>> dumpScreen() async {
    try {
      final result = await _channel.invokeMethod<List>('dumpScreen');
      if (result == null) return [];
      return result.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    } catch (e) {
      return [];
    }
  }

  /// Take a screenshot and return it as a Base64 encoded string.
  /// Note: Requires Android 11 (API 30) or higher.
  Future<String?> takeScreenshot() async {
    try {
      final result = await _channel
          .invokeMethod<String>('takeScreenshot')
          .timeout(const Duration(seconds: 4));
      return result;
    } catch (e) {
      return null;
    }
  }

  /// Captures a downscaled pre-action thumbnail JPEG with physical display
  /// dimensions, returning `null` on OS cooldown, Android < 11, or `FLAG_SECURE`.
  Future<ThumbnailCapture?> takeThumbnailScreenshot({
    int maxWidthPx = 480,
    int quality = 50,
  }) async {
    try {
      final res = await _invoke<Map>('takeThumbnailScreenshot', {
        'maxWidthPx': maxWidthPx,
        'quality': quality,
      });
      if (res == null) return null;
      final rawBytes = res['bytes'];
      final Uint8List? bytes = rawBytes is Uint8List
          ? rawBytes
          : (rawBytes is List ? Uint8List.fromList(rawBytes.cast<int>()) : null);
      final screenW = (res['screen_width'] as num?)?.toInt() ?? 0;
      final screenH = (res['screen_height'] as num?)?.toInt() ?? 0;
      if (bytes == null || bytes.isEmpty || screenW <= 0 || screenH <= 0) {
        return null;
      }
      return ThumbnailCapture(
        bytes: bytes,
        screenWidth: screenW,
        screenHeight: screenH,
      );
    } catch (_) {
      return null;
    }
  }

  /// Reads raw nodes, foreground/visible packages, password-field status, and
  /// formatted LLM text in a single native IPC pass (with fallback to legacy
  /// `dumpScreen` + `getCurrentPackage` for un-updated test mocks).
  Future<ScreenSnapshot> captureScreenSnapshot({
    required bool compressed,
    String taskGoal = '',
  }) async {
    List<Map<String, dynamic>> nodes = const [];
    String? packageName;
    List<String> visiblePackages = const [];
    bool hasVisiblePasswordField = false;

    bool usedMetaChannel = false;
    try {
      final meta = await _channel.invokeMethod<Map>('dumpScreenWithMeta');
      if (meta != null) {
        usedMetaChannel = true;
        final rawNodes = meta['nodes'];
        if (rawNodes is List) {
          nodes = rawNodes
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        }
        packageName = meta['packageName']?.toString();
        final rawVisible = meta['visiblePackages'];
        if (rawVisible is List) {
          visiblePackages = rawVisible
              .map((e) => e.toString())
              .where((s) => s.isNotEmpty)
              .toList();
        } else if (packageName != null && packageName.isNotEmpty) {
          visiblePackages = [packageName];
        }
        hasVisiblePasswordField = meta['hasVisiblePasswordField'] == true;
      }
    } catch (_) {
      usedMetaChannel = false;
    }

    if (!usedMetaChannel) {
      nodes = await dumpScreen();
      packageName = await getCurrentPackage();
      if (packageName != null && packageName.isNotEmpty) {
        visiblePackages = [packageName];
      }
    }

    final formatted = ScreenFormatter.formatNodes(
      nodes: nodes,
      packageName: packageName,
      task: taskGoal,
      compressed: compressed,
    );

    return ScreenSnapshot(
      nodes: nodes,
      packageName: packageName,
      visiblePackages: visiblePackages,
      hasVisiblePasswordField: hasVisiblePasswordField,
      formattedText: formatted,
    );
  }

  /// Get a simplified text description of the current screen for the LLM
  Future<String> getScreenDescription() async {
    final nodes = await dumpScreen();
    if (nodes.isEmpty) {
      return 'Could not read screen. Make sure accessibility service is enabled.';
    }
    final pkg = await getCurrentPackage();
    return ScreenFormatter.formatDetailed(nodes: nodes, packageName: pkg);
  }

  /// Get a highly compressed text description of the screen for the LLM
  Future<String> getCompressedScreenDescription(String task) async {
    final nodes = await dumpScreen();
    if (nodes.isEmpty) {
      return 'Could not read screen. Make sure accessibility service is enabled.';
    }
    final pkg = await getCurrentPackage();
    final screenString = ScreenFormatter.formatCompressed(
      nodes: nodes,
      packageName: pkg,
      task: task,
    );
    developer.log('Screen Dump Extracted:\n$screenString', name: 'ScreenAutomation');
    return screenString;
  }

  static List<int>? _parseBounds(dynamic raw) {
    if (raw is List && raw.length >= 4) {
      return raw.take(4).map((e) => (e as num).round()).toList();
    }
    return null;
  }

  /// Click an element by its visible text
  Future<bool> clickByText(String text) async {
    try {
      return await _channel.invokeMethod<bool>('clickByText', {'text': text}) ??
          false;
    } catch (e) {
      return false;
    }
  }

  /// Clicks an element by visible text and returns matched/clicked bounds and tap point.
  Future<DetailedActionResult> clickByTextDetailed(String text) async {
    try {
      final res = await _channel.invokeMethod<Map>(
        'clickByTextDetailed',
        {'text': text},
      );
      if (res != null) {
        return DetailedActionResult(
          success: res['success'] == true,
          targetBounds: _parseBounds(res['target_bounds']),
          clickedBounds: _parseBounds(res['clicked_bounds']),
          tapX: (res['tap_x'] as num?)?.toDouble(),
          tapY: (res['tap_y'] as num?)?.toDouble(),
        );
      }
    } catch (_) {}
    final ok = await clickByText(text);
    return DetailedActionResult(success: ok);
  }

  /// Click at specific screen coordinates
  Future<bool> clickAt(double x, double y) async {
    try {
      return await _channel
              .invokeMethod<bool>('clickAt', {'x': x, 'y': y}) ??
          false;
    } catch (e) {
      return false;
    }
  }

  /// Type text into an editable field
  Future<bool> typeText(String text, {String? fieldHint}) async {
    try {
      return await _channel.invokeMethod<bool>(
              'typeText', {'text': text, 'fieldHint': fieldHint}) ??
          false;
    } catch (e) {
      return false;
    }
  }

  /// Types text into an editable field and returns matched bounds and tap center.
  Future<DetailedActionResult> typeTextDetailed(
    String text, {
    String? fieldHint,
  }) async {
    try {
      final res = await _channel.invokeMethod<Map>(
        'typeTextDetailed',
        {'text': text, 'fieldHint': fieldHint},
      );
      if (res != null) {
        return DetailedActionResult(
          success: res['success'] == true,
          targetBounds: _parseBounds(res['target_bounds']),
          clickedBounds: _parseBounds(res['clicked_bounds']),
          tapX: (res['tap_x'] as num?)?.toDouble(),
          tapY: (res['tap_y'] as num?)?.toDouble(),
        );
      }
    } catch (_) {}
    final ok = await typeText(text, fieldHint: fieldHint);
    return DetailedActionResult(success: ok);
  }

  /// Press the Enter/Search key on the keyboard
  Future<bool> pressEnter() async {
    try {
      return await _channel.invokeMethod<bool>('pressEnter') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Scroll in a direction ("down", "up")
  Future<bool> scroll(String direction, {String? target}) async {
    try {
      return await _channel.invokeMethod<bool>(
              'scroll', {'direction': direction, 'target': target}) ??
          false;
    } catch (e) {
      return false;
    }
  }

  /// Swipe from one point to another
  Future<bool> swipe(
      double startX, double startY, double endX, double endY) async {
    try {
      return await _channel.invokeMethod<bool>('swipe', {
            'startX': startX,
            'startY': startY,
            'endX': endX,
            'endY': endY,
          }) ??
          false;
    } catch (e) {
      return false;
    }
  }

  /// Press the back button
  Future<bool> pressBack() async {
    try {
      return await _channel.invokeMethod<bool>('pressBack') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Press the home button
  Future<bool> pressHome() async {
    try {
      return await _channel.invokeMethod<bool>('pressHome') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Show a native Android Toast message
  Future<void> showToast(String message) async {
    try {
      await _channel.invokeMethod('showToast', {'message': message});
    } catch (e) {
      // ignore
    }
  }

  /// Open notifications panel
  Future<bool> openNotifications() async {
    try {
      return await _channel.invokeMethod<bool>('openNotifications') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Get current foreground app package name
  Future<String?> getCurrentPackage() async {
    try {
      return await _channel.invokeMethod<String>('getCurrentPackage');
    } catch (e) {
      return null;
    }
  }

  /// Lock device screen (requires Android 9+)
  Future<bool> lockScreen() async {
    try {
      return await _channel.invokeMethod<bool>('lockScreen') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Check if device Keyguard (lockscreen) is currently engaged
  Future<bool> isKeyguardLocked() async {
    try {
      return await _invoke<bool>('isKeyguardLocked') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Check if the display is currently turned on/interactive
  Future<bool> isScreenInteractive() async {
    try {
      return await _invoke<bool>('isScreenInteractive') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Check if the user has touched or scrolled the screen recently
  Future<bool> isUserInteracting({int windowMs = 30000}) async {
    try {
      return await _invoke<bool>(
              'isUserInteracting', {'windowMs': windowMs}) ??
          false;
    } catch (e) {
      return false;
    }
  }

  /// Turn on the screen from sleep
  Future<bool> wakeScreen() async {
    try {
      return await _invoke<bool>('wakeScreen') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Opens native document picker to select a JSON file from device storage or SD card.
  /// Returns the file content as a String, or null if cancelled.
  Future<String?> pickJsonFile() async {
    try {
      final content = await _channel.invokeMethod<String>('pickJsonFile');
      return content;
    } catch (e) {
      developer.log('Failed to pick JSON file: $e', name: 'PrivateAgent');
      return null;
    }
  }

  /// Saves a JSON file to the device's public Downloads directory via MediaStore.
  /// Returns the relative or absolute saved file path.
  Future<String?> saveJsonFileToDownloads(String fileName, String content) async {
    try {
      final savedPath = await _channel.invokeMethod<String>('saveJsonFileToDownloads', {
        'fileName': fileName,
        'content': content,
      });
      return savedPath;
    } catch (e) {
      developer.log('Failed to save JSON file to Downloads: $e', name: 'PrivateAgent');
      return null;
    }
  }

  /// Start persistent 24/7 background listener service
  Future<bool> startBackgroundService({
    String? status,
    String? botToken,
    bool? telegramEnabled,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('startBackgroundService', {
        if (status != null) 'status': status,
        if (botToken != null) 'botToken': botToken,
        if (telegramEnabled != null) 'telegramEnabled': telegramEnabled,
      }) ?? false;
    } catch (e) {
      developer.log('Failed to start background service: $e', name: 'PrivateAgent');
      return false;
    }
  }

  /// Stop persistent 24/7 background listener service
  Future<bool> stopBackgroundService() async {
    try {
      return await _channel.invokeMethod<bool>('stopBackgroundService') ?? false;
    } catch (e) {
      developer.log('Failed to stop background service: $e', name: 'PrivateAgent');
      return false;
    }
  }

  /// Check if the persistent background listener service is active
  Future<bool> isBackgroundServiceRunning() async {
    try {
      return await _channel.invokeMethod<bool>('isBackgroundServiceRunning') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Request exemption from Android battery optimizations (Doze mode)
  Future<bool> requestIgnoreBatteryOptimizations() async {
    try {
      return await _channel.invokeMethod<bool>('requestIgnoreBatteryOptimizations') ?? false;
    } catch (e) {
      developer.log('Failed to request battery optimization ignore: $e', name: 'PrivateAgent');
      return false;
    }
  }

  /// Check if the app is currently exempt from battery optimizations
  Future<bool> isIgnoringBatteryOptimizations() async {
    try {
      return await _channel.invokeMethod<bool>('isIgnoringBatteryOptimizations') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Notify native Android layer that Dart MethodCallHandler is registered and ready
  Future<bool> markDartReady() async {
    try {
      return await _invoke<bool>('markDartReady') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Query any routine ID that triggered activity launch while locked/backgrounded
  Future<String?> getPendingRoutine() async {
    try {
      return await _invoke<String>('getPendingRoutine');
    } catch (e) {
      return null;
    }
  }

  /// Drain all pending routine triggers queued before Dart became ready
  Future<List<String>> getPendingRoutines() async {
    try {
      final list = await _invoke<List>('getPendingRoutines');
      if (list == null) return [];
      return list.map((e) => e.toString()).toList();
    } catch (e) {
      return [];
    }
  }

  /// Drain pending routine triggers including preserved postponed trigger metadata.
  Future<List<Map<String, dynamic>>> getPendingRoutineTriggers() async {
    try {
      final list = await _invoke<List>('getPendingRoutineTriggers');
      if (list == null) return [];
      return list
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();
    } catch (e) {
      return [];
    }
  }

  /// Drain all pending native trigger events queued while Dart engine was booting.
  Future<List<Map<String, dynamic>>> getPendingTriggerEvents() async {
    try {
      final list = await _invoke<List>('getPendingTriggerEvents');
      if (list == null) return [];
      return list
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();
    } catch (e) {
      return [];
    }
  }

  /// Sync active routine trigger index to native Android listeners & receivers.
  Future<bool> syncTriggerIndex(Map<String, dynamic> index) async {
    try {
      return await _invoke<bool>('syncTriggerIndex', {'index': index}) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Schedule a native exact/inexact routine alarm, optionally carrying postponed trigger context.
  Future<bool> scheduleRoutineAlarm({
    required String routineId,
    required int delaySeconds,
    String? triggerId,
    String? triggerType,
    String? triggerPayloadJson,
  }) async {
    try {
      return await _invoke<bool>('scheduleRoutineAlarm', {
        'routineId': routineId,
        'delaySeconds': delaySeconds,
        if (triggerId != null) 'triggerId': triggerId,
        if (triggerType != null) 'triggerType': triggerType,
        if (triggerPayloadJson != null)
          'triggerPayloadJson': triggerPayloadJson,
      }) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Cancel scheduled alarms for [routineId] (or a specific [triggerId]).
  Future<bool> cancelRoutineAlarm(String routineId, {String? triggerId}) async {
    try {
      return await _invoke<bool>('cancelRoutineAlarm', {
        'routineId': routineId,
        if (triggerId != null) 'triggerId': triggerId,
      }) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Check whether PrivateAgent's NotificationListenerService is enabled in Android settings.
  Future<bool> isNotificationAccessEnabled() async {
    try {
      return await _invoke<bool>('isNotificationAccessEnabled') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Open Android's Notification Listener Settings screen.
  Future<bool> openNotificationAccessSettings() async {
    try {
      return await _invoke<bool>('openNotificationAccessSettings') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Check Android runtime permissions by exact manifest permission string.
  Future<Map<String, bool>> checkNativePermissions(
    List<String> permissions,
  ) async {
    try {
      final res = await _invoke<Map>('checkNativePermissions', {
        'permissions': permissions,
      });
      if (res == null) return const {};
      return res.map((k, v) => MapEntry(k.toString(), v == true));
    } catch (e) {
      return const {};
    }
  }

  /// Request Android runtime permissions via native ActivityCompat dialog.
  Future<Map<String, bool>> requestNativePermissions(
    List<String> permissions,
  ) async {
    try {
      final res = await _channel
          .invokeMapMethod<String, dynamic>(
            'requestNativePermissions',
            {'permissions': permissions},
          )
          .timeout(const Duration(seconds: 30));
      if (res == null) return const {};
      return res.map((k, v) => MapEntry(k.toString(), v == true));
    } catch (e) {
      return const {};
    }
  }

  static const Map<TriggerPermissionType, String> _runtimePermNameMap = {
    TriggerPermissionType.receiveSms: 'android.permission.RECEIVE_SMS',
    TriggerPermissionType.readPhoneState: 'android.permission.READ_PHONE_STATE',
    TriggerPermissionType.readCallLog: 'android.permission.READ_CALL_LOG',
    TriggerPermissionType.contacts: 'android.permission.READ_CONTACTS',
  };

  /// Checks grant status for a set of [TriggerPermissionType] values.
  Future<Map<TriggerPermissionType, bool>> checkTriggerPermissions(
    Iterable<TriggerPermissionType> types,
  ) async {
    final result = <TriggerPermissionType, bool>{};
    final runtimePerms = <String>[];
    for (final t in types) {
      if (t == TriggerPermissionType.exactAlarm) {
        result[t] = await canScheduleExactAlarms();
      } else if (t == TriggerPermissionType.notificationAccess) {
        result[t] = await isNotificationAccessEnabled();
      } else if (_runtimePermNameMap.containsKey(t)) {
        runtimePerms.add(_runtimePermNameMap[t]!);
      }
    }
    if (runtimePerms.isNotEmpty) {
      final statuses = await checkNativePermissions(runtimePerms);
      for (final entry in _runtimePermNameMap.entries) {
        if (types.contains(entry.key)) {
          result[entry.key] = statuses[entry.value] ?? false;
        }
      }
    }
    return result;
  }

  /// Requests or opens system settings for a given [TriggerPermissionType].
  Future<void> requestTriggerPermission(TriggerPermissionType type) async {
    if (type == TriggerPermissionType.exactAlarm) {
      await requestExactAlarmPermission();
    } else if (type == TriggerPermissionType.notificationAccess) {
      await openNotificationAccessSettings();
    } else {
      final perm = _runtimePermNameMap[type];
      if (perm != null) {
        await requestNativePermissions([perm]);
      }
    }
  }

  /// Query any telegram message that triggered activity launch while locked/backgrounded
  Future<Map<String, String>?> getPendingTelegramMessage() async {
    try {
      final res = await _channel
          .invokeMapMethod<String, String>('getPendingTelegramMessage')
          .timeout(_channelTimeout);
      return res;
    } catch (e) {
      return null;
    }
  }

  /// Drain all pending Telegram messages queued before Dart became ready
  Future<List<Map<String, String>>> getPendingTelegramMessages() async {
    try {
      final res = await _invoke<List>('getPendingTelegramMessages');
      if (res == null) return [];
      return res
          .whereType<Map>()
          .map((m) => m.map((k, v) => MapEntry(k.toString(), v?.toString() ?? '')))
          .toList();
    } catch (e) {
      return [];
    }
  }

  /// Drain all pending Telegram inline-keyboard callback queries queued before Dart became ready
  Future<List<Map<String, String>>> getPendingTelegramCallbacks() async {
    try {
      final res = await _invoke<List>('getPendingTelegramCallbacks');
      if (res == null) return [];
      return res
          .whereType<Map>()
          .map((m) => m.map((k, v) => MapEntry(k.toString(), v?.toString() ?? '')))
          .toList();
    } catch (e) {
      return [];
    }
  }

  /// Drain any emergency stop request recorded natively while Dart channel was detached
  Future<({bool requested, bool clearQueue})> consumePendingStop() async {
    try {
      final res = await _invoke<Map>('consumePendingStop');
      if (res == null) return (requested: false, clearQueue: false);
      return (
        requested: res['requested'] == true,
        clearQueue: res['clearQueue'] == true,
      );
    } catch (e) {
      return (requested: false, clearQueue: false);
    }
  }

  /// Query local device media (photos, videos, documents) via Android MediaStore
  Future<List<Map<String, dynamic>>> queryDeviceMedia({
    String mediaType = 'any',
    String? query,
    int limit = 8,
  }) async {
    try {
      final res = await _channel.invokeMethod<List>('queryDeviceMedia', {
        'mediaType': mediaType,
        if (query != null && query.trim().isNotEmpty) 'query': query.trim(),
        'limit': limit,
      }).timeout(const Duration(seconds: 10));
      if (res == null) return [];
      return res
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();
    } catch (e) {
      developer.log('Failed to query device media: $e', name: 'PrivateAgent');
      return [];
    }
  }

  /// Copies a content:// URI or file path into app cache (enforces 50MB limit)
  Future<String?> copyMediaToCache(
    String uriOrPath, {
    String? fileName,
  }) async {
    try {
      return await _channel.invokeMethod<String>('copyMediaToCache', {
        'uriOrPath': uriOrPath,
        if (fileName != null && fileName.trim().isNotEmpty)
          'fileName': fileName.trim(),
      }).timeout(const Duration(seconds: 20));
    } catch (e) {
      developer.log('Failed to copy media to cache: $e', name: 'PrivateAgent');
      return null;
    }
  }

  /// Signal native service to reload Telegram poller configuration
  Future<bool> reloadTelegramPoller({
    String? botToken,
    bool? telegramEnabled,
  }) async {
    try {
      return await _invoke<bool>('reloadTelegramPoller', {
        if (botToken != null) 'botToken': botToken,
        if (telegramEnabled != null) 'telegramEnabled': telegramEnabled,
      }) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Move task to background without destroying the activity
  Future<bool> moveTaskToBack() async {
    try {
      return await _invoke<bool>('moveTaskToBack') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Bring PrivateAgent's MainActivity to the foreground (e.g. for in-app HITL prompts)
  Future<bool> bringAppToForeground() async {
    try {
      return await _invoke<bool>('bringAppToForeground') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Enable or disable FLAG_KEEP_SCREEN_ON on MainActivity during active execution
  Future<bool> setKeepScreenOn(bool enabled) async {
    try {
      return await _invoke<bool>('setKeepScreenOn', {'enabled': enabled}) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Enable or disable setShowWhenLocked so lockscreen UI can be uncovered when swiping/unlocking
  Future<bool> setShowWhenLocked(bool enabled) async {
    try {
      return await _invoke<bool>('setShowWhenLocked', {'enabled': enabled}) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Keep screen awake across ALL apps via invisible 1x1 Accessibility Overlay with FLAG_KEEP_SCREEN_ON
  Future<bool> setTaskKeepAwake(bool enabled, {String owner = 'task_executor'}) async {
    try {
      return await _invoke<bool>('setTaskKeepAwake', {
        'enabled': enabled,
        'owner': owner,
      }) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Sync the native draggable floating Stop pill across apps
  Future<bool> updateStopOverlayState({
    required bool visible,
    String? label,
    int queuedCount = 0,
  }) async {
    try {
      return await _invoke<bool>('updateStopOverlay', {
        'visible': visible,
        if (label != null) 'label': label,
        'queuedCount': queuedCount,
      }) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Check if Display Over Other Apps (SYSTEM_ALERT_WINDOW) is granted
  Future<bool> checkOverlayPermission() async {
    try {
      return await _invoke<bool>('checkOverlayPermission') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Open Android system screen to grant Display Over Other Apps permission
  Future<bool> requestOverlayPermission() async {
    try {
      return await _invoke<bool>('requestOverlayPermission') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Check if app can show Full Screen Intents over lockscreen (Android 14+)
  Future<bool> canUseFullScreenIntent() async {
    try {
      return await _invoke<bool>('canUseFullScreenIntent') ?? true;
    } catch (e) {
      return true;
    }
  }

  /// Open Android system settings to allow Full Screen Intents over lockscreen (Android 14+)
  Future<bool> requestFullScreenIntentPermission() async {
    try {
      return await _invoke<bool>('requestFullScreenIntentPermission') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Launch an application by package name directly from native Android context
  Future<bool> launchPackage(String packageName) async {
    try {
      return await _invoke<bool>('launchPackage', {'packageName': packageName}) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Elevate MacroForegroundService into active execution mode (bright wake lock + high-priority notification)
  Future<bool> startExecutionMode(String title) async {
    try {
      return await _invoke<bool>('startRoutineForegroundService', {'title': title}) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Return MacroForegroundService to low-power listener mode after execution
  Future<bool> stopExecutionMode({bool returnToListener = true}) async {
    try {
      return await _invoke<bool>(
        'stopRoutineForegroundService',
        {'returnToListener': returnToListener},
      ) ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Releases the native routine execution wake lock if held.
  Future<bool> releaseWakeLock() async {
    try {
      return await _invoke<bool>('releaseWakeLock') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Request keyguard dismissal from Android system and wait up to 5s for completion
  Future<bool> dismissKeyguard() async {
    try {
      return await _channel
              .invokeMethod<bool>('dismissKeyguard')
              .timeout(const Duration(seconds: 5), onTimeout: () => false) ??
          false;
    } catch (e) {
      return false;
    }
  }

  /// Check if the app is allowed to schedule exact alarms
  Future<bool> canScheduleExactAlarms() async {
    try {
      return await _channel.invokeMethod<bool>('canScheduleExactAlarms') ?? true;
    } catch (e) {
      return true;
    }
  }

  /// Request user permission to schedule exact alarms (Alarms & Reminders)
  Future<bool> requestExactAlarmPermission() async {
    try {
      return await _channel.invokeMethod<bool>('requestExactAlarmPermission') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Open application details settings (for OEM autostart / high background power)
  Future<bool> openAppDetailsSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openAppDetailsSettings') ?? false;
    } catch (e) {
      return false;
    }
  }

  /// Fetch installed app versionName, versionCode, and packageName from Android.
  /// Falls back to [AppVersionInfo.fallback] in headless/test environments.
  Future<AppVersionInfo> getAppVersionInfo() async {
    try {
      final result = await _invoke<Map<dynamic, dynamic>>('getAppVersionInfo');
      if (result != null) {
        final versionName = result['versionName']?.toString().trim() ?? '';
        final buildNumber = result['versionCode']?.toString().trim() ?? '';
        final packageName = result['packageName']?.toString().trim() ?? '';
        if (versionName.isNotEmpty) {
          return AppVersionInfo(
            versionName: versionName,
            buildNumber: buildNumber.isNotEmpty
                ? buildNumber
                : AppVersionInfo.defaultBuildNumber,
            packageName:
                packageName.isNotEmpty ? packageName : FlavorConfig.packageName,
          );
        }
      }
    } catch (_) {}
    return AppVersionInfo.fallback();
  }
}
