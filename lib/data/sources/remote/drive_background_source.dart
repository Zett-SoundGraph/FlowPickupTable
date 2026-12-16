import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';

/// Keeps a copy of one public Google Drive image in the app's own folder.
///
/// No sign-in or API key: a file shared as "anyone with the link" downloads
/// from drive.usercontent.google.com. Change detection, like FrameUpdater's
/// Drive sync, compares the file's Last-Modified and size from a HEAD request
/// with the copy on disk, so the image is downloaded only when it changed.
/// Replacing the file in Drive ("Replace existing file") keeps its link.
class DriveBackgroundSource {
  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 60),
      // A browser agent: Drive answers some clients with an HTML page.
      headers: <String, String>{'User-Agent': 'Mozilla/5.0'},
    ),
  );

  static const String _imageName = 'drive_background';
  static const String _stampName = 'drive_background.json';

  Directory? _dir;

  /// `<app support>/background`, private to the app (no permission needed).
  Future<Directory> _folder() async {
    final Directory dir = _dir ??= Directory(
      '${(await getApplicationSupportDirectory()).path}/background',
    );
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// The downloaded image, or `null` when there is none yet.
  Future<File?> current() async {
    try {
      final File stamp = await _stampFile();
      if (!await stamp.exists()) return null;
      final Map<String, dynamic> json =
          jsonDecode(await stamp.readAsString()) as Map<String, dynamic>;
      final File image = File(json['path'] as String);
      return await image.exists() ? image : null;
    } catch (_) {
      return null;
    }
  }

  /// 1. HEAD the file: Last-Modified + Content-Length.
  /// 2. Same as the saved copy: nothing to do.
  /// 3. Otherwise download to a temp file, check it is an image of the
  ///    announced size, then swap it in and save the new stamp.
  /// Errors leave the saved copy as it is.
  Future<void> sync(String shareLink) async {
    final String? id = fileIdOf(shareLink);
    if (id == null) return;
    final String url =
        'https://drive.usercontent.google.com/download?id=$id&export=download';
    try {
      final Response<void> head = await _dio.head<void>(url);
      final String stamp = _stampOf(id, head.headers);
      final File? saved = await current();
      if (saved != null && stamp == await _savedStamp()) return;

      final Directory dir = await _folder();
      final String ext = _extensionOf(head.headers.value('content-type'));
      if (ext.isEmpty) return; // Not an image (e.g. a sign-in page).
      final File temp = File('${dir.path}/$_imageName.part');
      final Response<dynamic> res = await _dio.download(url, temp.path);
      final String? type = res.headers.value('content-type');
      final int? length =
          int.tryParse(res.headers.value('content-length') ?? '');
      if (_extensionOf(type).isEmpty ||
          (length != null && length != await temp.length())) {
        await temp.delete();
        return;
      }
      // A new name per version, so the screen never reads a half-written
      // file and the old decoded image is not reused.
      final File image = File(
        '${dir.path}/${_imageName}_${DateTime.now().millisecondsSinceEpoch}$ext',
      );
      await temp.rename(image.path);
      await (await _stampFile()).writeAsString(
        jsonEncode(<String, String>{'stamp': stamp, 'path': image.path}),
      );
      await _deleteOthers(dir, keep: image.path);
    } catch (_) {
      // Offline or Drive refused: keep the saved copy, try next time.
    }
  }

  /// The file id in a Drive share link (`/file/d/<id>/...` or `?id=<id>`).
  static String? fileIdOf(String link) {
    final RegExpMatch? path = RegExp(r'/d/([A-Za-z0-9_-]+)').firstMatch(link);
    if (path != null) return path.group(1);
    final String? query = Uri.tryParse(link)?.queryParameters['id'];
    return (query != null && query.isNotEmpty) ? query : null;
  }

  String _stampOf(String id, Headers headers) =>
      '$id|${headers.value('last-modified') ?? ''}|'
      '${headers.value('content-length') ?? ''}';

  Future<File> _stampFile() async =>
      File('${(await _folder()).path}/$_stampName');

  Future<String?> _savedStamp() async {
    try {
      final File file = await _stampFile();
      if (!await file.exists()) return null;
      final Map<String, dynamic> json =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      return json['stamp'] as String?;
    } catch (_) {
      return null;
    }
  }

  /// `.jpg` / `.png` / `.webp` / `.gif` for an image content type, else ''.
  String _extensionOf(String? contentType) {
    final String type = (contentType ?? '').toLowerCase();
    if (type.startsWith('image/jpeg')) return '.jpg';
    if (type.startsWith('image/png')) return '.png';
    if (type.startsWith('image/webp')) return '.webp';
    if (type.startsWith('image/gif')) return '.gif';
    return '';
  }

  Future<void> _deleteOthers(Directory dir, {required String keep}) async {
    await for (final FileSystemEntity e in dir.list()) {
      if (e is File &&
          e.path != keep &&
          e.path.split('/').last.startsWith('${_imageName}_')) {
        try {
          await e.delete();
        } catch (_) {}
      }
    }
  }
}
