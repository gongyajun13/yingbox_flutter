import 'package:flutter/services.dart';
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

Future<YbDownloadEnqueueResult?> enqueueVideoDownload(
  String url,
  String title, {
  required bool Function() isActive,
}) async {
  if (!isActive()) return null;
  final result = await YbDownloads.enqueue(url, title);
  if (result != null || !isActive()) return result;
  if (!await pickDownloadDirectory() || !isActive()) return null;
  final retry = await YbDownloads.enqueue(url, title);
  if (retry == null) throw PlatformException(code: 'download_directory');
  return retry;
}

Future<bool> pickDownloadDirectory() async {
  final folder = await YbMedia.pickManageFolder();
  if (folder == null) return false;
  await YbDownloads.setDirectory(folder.uri);
  return true;
}
