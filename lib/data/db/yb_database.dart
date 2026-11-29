import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// 本地库：播放进度 / 观看历史 / 下载记录（M3 加表）。
/// 选择 sqflite 而不是 drift：Flutter 3.38 的 meta 版本钉死导致 drift_dev 无法解析，
/// 而这里的表结构很小，手写 SQL 反而没有代码生成负担。
class YbDatabase {
  YbDatabase._(this._db);

  final Database _db;

  static const _version = 1;
  static const _fileName = 'yingbox.db';

  static Future<YbDatabase> open() async {
    final dir = await getDatabasesPath();
    final db = await openDatabase(
      p.join(dir, _fileName),
      version: _version,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE play_progress(
            uri TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            position_ms INTEGER NOT NULL,
            duration_ms INTEGER NOT NULL,
            updated_at INTEGER NOT NULL
          )
        ''');
        await db.execute(
          'CREATE INDEX idx_play_progress_updated ON play_progress(updated_at DESC)',
        );
      },
    );
    return YbDatabase._(db);
  }

  Database get raw => _db;

  Future<void> close() => _db.close();
}
