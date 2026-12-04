import 'package:flutter/services.dart';

enum YbDownloadStatus { waiting, running, paused, cancelled, failed, done }

class YbDownloadTask {
  YbDownloadTask.fromMap(Map<Object?, Object?> map)
    : id = map['id'] as String,
      title = map['title'] as String,
      displayName = map['displayName'] as String,
      uri = map['uri'] as String,
      downloaded = map['downloaded'] as int,
      total = map['total'] as int,
      speed = map['speed'] as int,
      error = map['error'] as String,
      merging = map['phase'] == 'merging',
      status = YbDownloadStatus.values.byName(
        (map['status'] as String).toLowerCase(),
      );

  final String id;
  final String title;
  final String displayName;
  final String uri;
  final int downloaded;
  final int total;
  final int speed;
  final String error;
  final bool merging;
  final YbDownloadStatus status;

  String get name => displayName.isEmpty ? title : displayName;
  String get videoId => 'download:$uri';
  bool get finished => status == YbDownloadStatus.done;
  bool get active =>
      status == YbDownloadStatus.running || status == YbDownloadStatus.waiting;
  double? get progress =>
      total > 0 ? (downloaded / total).clamp(0.0, 1.0) : null;
}

class YbDownloadSnapshot {
  YbDownloadSnapshot.fromMap(Map<Object?, Object?> map)
    : tasks = [
        for (final task in map['tasks'] as List)
          YbDownloadTask.fromMap(task as Map<Object?, Object?>),
      ],
      directory = map['directory'] as String?,
      onlyWifi = map['onlyWifi'] as bool,
      notifications = map['notifications'] as bool,
      notificationsAllowed = map['notificationsAllowed'] as bool,
      concurrency = map['concurrency'] as int;

  final List<YbDownloadTask> tasks;
  final String? directory;
  final bool onlyWifi;
  final bool notifications;
  final bool notificationsAllowed;
  final int concurrency;
}

class YbDownloadEnqueueResult {
  const YbDownloadEnqueueResult({
    required this.taskId,
    required this.alreadyExists,
  });

  final String taskId;
  final bool alreadyExists;
}

abstract final class YbDownloads {
  static const _methods = MethodChannel('yingbox_core/downloads');
  static const _events = EventChannel('yingbox_core/download_events');

  static final snapshots = _events.receiveBroadcastStream().map(
    (event) => YbDownloadSnapshot.fromMap(event as Map<Object?, Object?>),
  );

  static Future<void> startQueue() => _methods.invokeMethod('startQueue');
  static Future<void> requestNotifications() =>
      _methods.invokeMethod('requestNotifications');
  static Future<void> setDirectory(String uri) =>
      _methods.invokeMethod('setDirectory', {'uri': uri});
  /// A null result means the user needs to grant access to a download folder.
  static Future<YbDownloadEnqueueResult?> enqueue(
    String url,
    String title,
  ) async {
    final result = await _methods.invokeMapMethod<String, Object?>(
      'enqueue',
      {'url': url, 'title': title},
    );
    if (result == null) return null;
    return YbDownloadEnqueueResult(
      taskId: result['taskId'] as String,
      alreadyExists: result['alreadyExists'] as bool,
    );
  }
  static Future<void> pause(String id) => _task('pause', id);
  static Future<void> resume(String id) => _task('resume', id);
  static Future<void> cancel(String id) => _task('cancel', id);
  static Future<void> dismiss(String id) => _task('dismiss', id);
  static Future<void> delete(String id) => _task('delete', id);
  static Future<List<String>> dismissMany(Iterable<String> ids) =>
      _batch('dismissMany', ids);
  static Future<List<String>> deleteMany(Iterable<String> ids) =>
      _batch('deleteMany', ids);
  static Future<void> restart(String id) => _task('restart', id);
  static Future<void> move(String id, int offset) =>
      _methods.invokeMethod('move', {'id': id, 'offset': offset});
  static Future<void> setWifi(bool value) =>
      _methods.invokeMethod('setWifi', {'value': value});
  static Future<void> setNotifications(bool value) =>
      _methods.invokeMethod('setNotifications', {'value': value});
  static Future<void> setConcurrency(int value) =>
      _methods.invokeMethod('setConcurrency', {'value': value});

  static Future<List<String>> _batch(String method, Iterable<String> ids) async =>
      await _methods.invokeListMethod<String>(method, {'ids': ids.toList()}) ??
      const [];

  static Future<void> _task(String method, String id) =>
      _methods.invokeMethod(method, {'id': id});
}
