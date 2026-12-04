import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yingbox_core/yingbox_core.dart';

final downloadsProvider = StreamProvider<YbDownloadSnapshot>(
  (ref) => YbDownloads.snapshots,
);

bool canDownloadVideo(Uri? uri) =>
    uri != null &&
    uri.scheme == 'https' &&
    uri.host.isNotEmpty &&
    !uri.path.toLowerCase().endsWith('.mpd');

Future<bool> enqueueVideoDownload(
  WidgetRef ref,
  String url,
  String title, {
  required bool Function() isActive,
}) async {
  final snapshot =
      ref.read(downloadsProvider).value ??
      await ref.read(downloadsProvider.future);
  if (!isActive()) return false;
  if (snapshot?.directory == null && !await pickDownloadDirectory()) {
    return false;
  }
  if (!isActive()) return false;
  await YbDownloads.enqueue(url, title);
  return true;
}

Future<bool> pickDownloadDirectory() async {
  final folder = await YbMedia.pickManageFolder();
  if (folder == null) return false;
  await YbDownloads.setDirectory(folder.uri);
  return true;
}
