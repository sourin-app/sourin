import 'dart:io';

import 'models.dart' show Progress;
import 'progress_origin.dart';

const _uuid = r'[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}';
final _iosDownload = RegExp(
  '^(?:/(?:private/)?var/mobile|/Users/[^/]+/Library/Developer/CoreSimulator/Devices/$_uuid/data)'
  '/Containers/Data/Application/$_uuid/Library/Application Support/downloads/'
  r'([^/]+)/([^/]+)$',
);

String iosLocalPathKey(String path) =>
    path.startsWith('/private/var/') ? path.substring('/private'.length) : path;

String _trimDirectory(String path) => path.replaceFirst(RegExp(r'/+$'), '');

Map<String, String> iosLocalProgressIds(
  Iterable<Progress> rows, {
  required String entryPath,
}) {
  final entry = iosLocalPathKey(entryPath);
  final directory = entry.substring(0, entry.lastIndexOf('/') + 1);
  final current = _iosDownload.firstMatch(entry);
  final direct = <String, String>{};
  final migrated = <String, String?>{};
  for (final row in rows) {
    if (row.provider != kProgressLocalProvider) continue;
    final path = iosLocalPathKey(row.nativeId);
    final file = path.substring(path.lastIndexOf('/') + 1);
    if (!isVideoFileName(file) ||
        (row.episodeId?.isNotEmpty == true && row.episodeId != file)) {
      continue;
    }
    final target = '$directory$file';
    if (path == target) {
      if (path == row.nativeId || !direct.containsKey(target)) {
        direct[target] = row.nativeId;
      }
      continue;
    }
    if (current == null || _iosDownload.firstMatch(path)?[1] != current[1]) {
      continue;
    }
    // 多个旧容器均有同名文件时，保留各自的历史，不猜测进度归属。
    migrated.update(target, (_) => null, ifAbsent: () => row.nativeId);
  }
  return {
    for (final item in migrated.entries)
      if (item.value != null) item.key: item.value!,
    ...direct,
  };
}

({String localPath, String? episodeTitle})? resolveIosLocalHistory(
  Progress progress, {
  required String dataDir,
  required String? configuredDir,
}) {
  final id = iosLocalPathKey(progress.nativeId);
  if (!dataDir.startsWith('/') ||
      progress.provider != kProgressLocalProvider ||
      !id.startsWith('/') ||
      id.contains('\x00') ||
      id.contains('\\') ||
      id.split('/').any((part) => part == '.' || part == '..')) {
    return null;
  }
  final downloads = '${_trimDirectory(dataDir)}/downloads';
  final configured = configuredDir == null ? null : _trimDirectory(configuredDir);
  final custom =
      configured != null &&
      configured.startsWith('/') &&
      !id.startsWith('${iosLocalPathKey(downloads)}/') &&
      id.startsWith('${iosLocalPathKey(configured)}/');
  final root = custom ? configured : downloads;
  final rootKey = iosLocalPathKey(root);
  final match = _iosDownload.firstMatch(id);
  final relative = id.startsWith('$rootKey/')
      ? id.substring(rootKey.length + 1).split('/')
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
