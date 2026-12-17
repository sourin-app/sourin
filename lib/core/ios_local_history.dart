import 'dart:io';

import 'models.dart' show Progress;
import 'progress_origin.dart';

const _uuid = r'[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}';
final _iosDownload = RegExp(
  '^(?:/(?:private/)?var/mobile|/Users/[^/]+/Library/Developer/CoreSimulator/Devices/$_uuid/data)'
  '/Containers/Data/Application/$_uuid/Library/Application Support/downloads/'
  r'([^/]+)/([^/]+)$',
);

({String localPath, String? episodeTitle})? resolveIosLocalHistory(
  Progress progress, {
  required String dataDir,
  required String? configuredDir,
}) {
  final id = progress.nativeId;
  if (!dataDir.startsWith('/') ||
      progress.provider != kProgressLocalProvider ||
      !id.startsWith('/') ||
      id.contains('\x00') ||
      id.contains('\\') ||
      id.split('/').any((part) => part == '.' || part == '..')) {
    return null;
  }
  final downloads = '$dataDir/downloads';
  final custom =
      configuredDir != null &&
      configuredDir.startsWith('/') &&
      !id.startsWith('$downloads/') &&
      id.startsWith('$configuredDir/');
  final root = custom ? configuredDir : downloads;
  final match = _iosDownload.firstMatch(id);
  final relative = id.startsWith('$root/')
      ? id.substring(root.length + 1).split('/')
      : match == null
      ? null
      : [match[1]!, match[2]!];
  if (relative == null || relative.length != 2) return null;
  final work = relative.first;
  final file = relative.last;
  final episodeId = progress.episodeId;
  if (work.isEmpty ||
      !isVideoFileName(file) ||
      (episodeId != null && episodeId.isNotEmpty && episodeId != file)) {
    return null;
  }
  final directory = '$root/$work';
  final path = '$directory/$file';
  if (FileSystemEntity.typeSync(root, followLinks: false) !=
          FileSystemEntityType.directory ||
      FileSystemEntity.typeSync(directory, followLinks: false) !=
          FileSystemEntityType.directory ||
      FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
    return null;
  }
  final title = progress.episodeTitle;
  return (
    localPath: path,
    episodeTitle: (title?.trim().isNotEmpty ?? false)
        ? title
        : mirrorProgressTitle(episodeTitle: '', episodeFileName: file),
  );
}
