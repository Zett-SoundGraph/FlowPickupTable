import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:pickup_table/core/constants/app_constants.dart';
import 'package:pickup_table/domain/entities/local_background_image.dart';

/// Reads the background folder on shared storage
/// (`<storage>/Pictures/PickupTable`).
///
/// Files copied there by another app (Files) are readable only with the
/// storage read permission, which MainActivity asks for at start.
class LocalBackgroundSource {
  static const Set<String> _imageExtensions = <String>{
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.gif',
  };

  Directory? _folder;

  /// `<storage>/Pictures/PickupTable`, from the app's own external folder
  /// (`<storage>/Android/data/<package>/files`); `null` when there is no
  /// external storage.
  Future<Directory?> _resolveFolder() async {
    if (_folder != null) return _folder;
    final Directory? appDir = await getExternalStorageDirectory();
    if (appDir == null) return null;
    final int cut = appDir.path.indexOf('/Android/');
    if (cut < 0) return null;
    final String root = appDir.path.substring(0, cut);
    _folder = Directory('$root/${AppConstants.localBackgroundFolder}');
    return _folder;
  }

  Future<void> ensureFolder() async {
    try {
      final Directory? folder = await _resolveFolder();
      if (folder != null && !await folder.exists()) {
        await folder.create(recursive: true);
      }
    } catch (_) {
      // Staff can still create the folder in the Files app.
    }
  }

  Future<LocalBackgroundImage?> find() async {
    try {
      final Directory? folder = await _resolveFolder();
      if (folder == null || !await folder.exists()) return null;
      final List<File> images = <File>[];
      await for (final FileSystemEntity entity in folder.list()) {
        if (entity is File && _isImage(entity.path)) images.add(entity);
      }
      if (images.isEmpty) return null;
      // Only one file is expected; with more, the first by name wins.
      images.sort((File a, File b) =>
          a.path.toLowerCase().compareTo(b.path.toLowerCase()));
      final File first = images.first;
      final FileStat stat = await first.stat();
      return LocalBackgroundImage(
        path: first.path,
        modifiedAt: stat.modified,
        size: stat.size,
      );
    } catch (_) {
      // No permission yet, or the folder is being written to: try next time.
      return null;
    }
  }

  bool _isImage(String path) {
    final String name = path.split('/').last;
    // Hidden / pending files (e.g. `.pending-...` while copying).
    if (name.startsWith('.')) return false;
    final int dot = name.lastIndexOf('.');
    if (dot < 0) return false;
    return _imageExtensions.contains(name.substring(dot).toLowerCase());
  }
}
