import 'package:sqflite/sqflite.dart';

import '../db/yb_database.dart';

class PlayProgress {
  const PlayProgress({
    required this.uri,
    required this.title,
    required this.positionMs,
    required this.durationMs,
    required this.updatedAt,
  });

  final String uri;
  final String title;
  final int positionMs;
  final int durationMs;
  final DateTime updatedAt;

  double get ratio => durationMs <= 0 ? 0 : positionMs / durationMs;

  int get resumePositionMs =>
      positionMs > 5000 && ratio < 0.95 && durationMs - positionMs >= 3000
      ? positionMs
      : 0;
}

/// 续播进度读写。每 5 秒 + 暂停/退出时由播放页写入。
class ProgressRepository {
  ProgressRepository(this._db);

  final YbDatabase _db;

  Future<void> save({
    required String uri,
    required String title,
    required int positionMs,
    required int durationMs,
  }) async {
    await _db.raw.insert('play_progress', {
      'uri': uri,
      'title': title,
      'position_ms': positionMs,
      'duration_ms': durationMs,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<PlayProgress?> of(String uri) async {
    final rows = await _db.raw.query(
      'play_progress',
      where: 'uri = ?',
      whereArgs: [uri],
      limit: 1,
    );
    return rows.isEmpty ? null : _map(rows.first);
  }

  /// 文件被删除 / 重命名后清掉它的续播记录，避免首页「继续观看」指向幽灵。
  Future<void> remove(String uri) async {
    await _db.raw.delete('play_progress', where: 'uri = ?', whereArgs: [uri]);
  }

  Future<List<PlayProgress>> recent({int limit = 20}) async {
    final rows = await _db.raw.query(
      'play_progress',
      orderBy: 'updated_at DESC',
      limit: limit,
    );
    return rows.map(_map).toList();
  }

  Future<List<PlayProgress>> onlineHistory() async {
    final rows = await _db.raw.query(
      'play_progress',
      where: 'uri LIKE ?',
      whereArgs: ['https://%'],
      orderBy: 'updated_at DESC',
    );
    return rows.map(_map).toList();
  }

  Future<void> recordOnlineOpen(String uri, String title) async {
    await _db.raw.transaction((txn) async {
      final updatedAt = DateTime.now().millisecondsSinceEpoch;
      final updated = await txn.update(
        'play_progress',
        {'updated_at': updatedAt},
        where: 'uri = ?',
        whereArgs: [uri],
      );
      if (updated > 0) return;
      await txn.insert('play_progress', {
        'uri': uri,
        'title': title,
        'position_ms': 0,
        'duration_ms': 0,
        'updated_at': updatedAt,
      });
    });
  }

  PlayProgress _map(Map<String, Object?> row) => PlayProgress(
    uri: row['uri'] as String,
    title: row['title'] as String,
    positionMs: row['position_ms'] as int,
    durationMs: row['duration_ms'] as int,
    updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int),
  );
}
