import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yingbox_core/yingbox_core.dart';

/// 排序口径：最近修改 / 名称 / 时长
enum LibrarySort { recent, name, duration }

extension LibrarySortLabel on LibrarySort {
  String get label => switch (this) {
    LibrarySort.recent => '最近添加',
    LibrarySort.name => '名称',
    LibrarySort.duration => '时长',
  };
}

/// 一次扫描的结果：是否拿到读取权限 + 视频列表。
class LibraryData {
  const LibraryData({required this.granted, required this.videos});

  final bool granted;
  final List<YbLocalVideo> videos;
}

/// 搜索入口的一次性请求：请求 → 页面取走 → 聚焦搜索框。
class SearchFocusController extends Notifier<int> {
  bool _pending = false;

  @override
  int build() => 0;

  void request() {
    _pending = true;
    state++;
  }

  /// 有待处理的请求则消费掉（只会被一帧拿一次）。
  bool take() {
    if (!_pending) return false;
    _pending = false;
    return true;
  }
}

final librarySearchFocusProvider = NotifierProvider<SearchFocusController, int>(
  SearchFocusController.new,
);

/// 媒体库扫描：权限 → MediaStore → 视频列表。
class LibraryController extends AsyncNotifier<LibraryData> {
  @override
  Future<LibraryData> build() => _load();

  Future<LibraryData> _load() async {
    final granted = await YbMedia.hasPermission();
    if (!granted) {
      return const LibraryData(granted: false, videos: []);
    }
    final videos = await YbMedia.listVideos();
    return LibraryData(granted: true, videos: videos);
  }

  Future<void> reload() async {
    state = const AsyncLoading();
    state = await AsyncValue.guard(_load);
  }

  /// 申请读取权限；拿到后立即重扫。
  Future<bool> requestPermission() async {
    final granted = await YbMedia.requestPermission();
    if (granted) {
      await reload();
    } else {
      // 明确把“未授权”写回状态，页面据此显示引导
      state = const AsyncData(LibraryData(granted: false, videos: []));
    }
    return granted;
  }
}

final libraryControllerProvider =
    AsyncNotifierProvider<LibraryController, LibraryData>(
      LibraryController.new,
    );

/// 当前筛选条件（排序 + 搜索词 + 文件夹）。
class LibraryQuery {
  const LibraryQuery({
    this.sort = LibrarySort.recent,
    this.keyword = '',
    this.folder,
  });

  final LibrarySort sort;
  final String keyword;

  /// null 表示「全部」
  final String? folder;

  LibraryQuery copyWith({
    LibrarySort? sort,
    String? keyword,
    String? folder,
    bool clearFolder = false,
  }) {
    return LibraryQuery(
      sort: sort ?? this.sort,
      keyword: keyword ?? this.keyword,
      folder: clearFolder ? null : (folder ?? this.folder),
    );
  }
}

class LibraryQueryController extends Notifier<LibraryQuery> {
  @override
  LibraryQuery build() => const LibraryQuery();

  void sort(LibrarySort sort) => state = state.copyWith(sort: sort);

  void search(String keyword) => state = state.copyWith(keyword: keyword);

  void folder(String? folder) => state = folder == null
      ? state.copyWith(clearFolder: true)
      : state.copyWith(folder: folder);
}

final libraryQueryProvider =
    NotifierProvider<LibraryQueryController, LibraryQuery>(
      LibraryQueryController.new,
    );

/// 文件夹 + 数量，按数量倒序。
final libraryFoldersProvider = Provider<List<(String, int)>>((ref) {
  final data = ref.watch(libraryControllerProvider).value;
  if (data == null) return const [];
  final counts = <String, int>{};
  for (final v in data.videos) {
    counts.update(v.folder, (n) => n + 1, ifAbsent: () => 1);
  }
  final entries = counts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return [for (final e in entries) (e.key, e.value)];
});

/// 过滤 + 排序后的列表。
final visibleVideosProvider = Provider<List<YbLocalVideo>>((ref) {
  final data = ref.watch(libraryControllerProvider).value;
  if (data == null || !data.granted) return const [];
  final query = ref.watch(libraryQueryProvider);
  final keyword = query.keyword.trim().toLowerCase();

  final list = data.videos.where((v) {
    if (query.folder != null && v.folder != query.folder) return false;
    if (keyword.isEmpty) return true;
    return v.title.toLowerCase().contains(keyword) ||
        v.folder.toLowerCase().contains(keyword);
  }).toList();

  switch (query.sort) {
    case LibrarySort.recent:
      list.sort((a, b) => b.dateModifiedMs.compareTo(a.dateModifiedMs));
    case LibrarySort.name:
      list.sort(
        (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
      );
    case LibrarySort.duration:
      list.sort((a, b) => b.durationMs.compareTo(a.durationMs));
  }
  return list;
});

/// 单个视频的封面路径（原生生成并缓存到应用 cache 目录）。
final videoThumbProvider = FutureProvider.family<String?, String>((
  ref,
  id,
) async {
  return YbMedia.thumbnail(id);
});
