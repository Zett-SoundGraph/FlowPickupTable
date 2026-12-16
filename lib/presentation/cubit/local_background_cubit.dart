import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:injectable/injectable.dart';

import 'package:pickup_table/core/constants/app_constants.dart';
import 'package:pickup_table/domain/entities/local_background_image.dart';
import 'package:pickup_table/domain/repositories/local_background_repository.dart';

/// The background image from the device's background folder, or `null` to
/// keep the built-in background.
///
/// Change detection follows YouFrameViewer's Google Drive sync
/// (GoogleDriveManager): remember what is shown (path, modified time, size),
/// compare on every check, and switch only to a complete file.
/// 1. The folder is checked at start and then every [_interval], so a
///    replaced image shows without restarting the app.
/// 2. A new or changed file is taken only once it is the same on two checks
///    in a row (a copy in progress keeps growing), and only if it decodes.
/// 3. A file that doesn't decode is skipped and the current image stays,
///    until the file changes again.
/// 4. An emptied folder goes back to the built-in background right away.
/// 5. The Google Drive image is synced at start and every
///    AppConstants.backgroundDriveCheckInterval; a new copy shows on the
///    next check like any other change.
@injectable
class LocalBackgroundCubit extends Cubit<LocalBackgroundImage?> {
  LocalBackgroundCubit(this._repository) : super(null) {
    unawaited(_start());
  }

  static const Duration _interval = Duration(seconds: 5);

  final LocalBackgroundRepository _repository;
  Timer? _timer;
  Timer? _driveTimer;
  bool _checking = false;

  /// A new or changed file seen once, waiting for the next check.
  LocalBackgroundImage? _pending;

  /// A file that failed to decode; not retried until it changes.
  LocalBackgroundImage? _rejected;

  Future<void> _start() async {
    await _repository.ensureFolder();
    // At start the file is not being copied: take it without waiting.
    await _check(waitForStable: false);
    if (isClosed) return;
    _timer = Timer.periodic(_interval, (_) => _check());
    _driveTimer = Timer.periodic(
      AppConstants.backgroundDriveCheckInterval,
      (_) => _syncDrive(),
    );
    await _syncDrive();
  }

  /// The Drive copy is written complete under a new name, so it can show
  /// without the two-check wait.
  Future<void> _syncDrive() async {
    await _repository.syncFromDrive();
    if (!isClosed) await _check(waitForStable: false);
  }

  Future<void> _check({bool waitForStable = true}) async {
    if (_checking) return;
    _checking = true;
    try {
      final LocalBackgroundImage? found = await _repository.find();
      if (isClosed) return;
      if (found == state) {
        _pending = null;
        return;
      }
      if (found == null) {
        _pending = null;
        _show(null);
        return;
      }
      if (found == _rejected) return;
      if (waitForStable && found != _pending) {
        _pending = found;
        return;
      }
      _pending = null;
      if (await _decodes(found.path)) {
        if (!isClosed) _show(found);
      } else {
        _rejected = found;
      }
    } finally {
      _checking = false;
    }
  }

  void _show(LocalBackgroundImage? image) {
    // Same path with new content: drop the decoded copy so it is read again.
    final LocalBackgroundImage? previous = state;
    if (previous != null) {
      unawaited(FileImage(File(previous.path)).evict());
    }
    emit(image);
  }

  /// Whether the file is a complete image (a cut-off copy doesn't decode).
  Future<bool> _decodes(String path) async {
    try {
      final ui.ImmutableBuffer buffer =
          await ui.ImmutableBuffer.fromFilePath(path);
      final ui.ImageDescriptor descriptor =
          await ui.ImageDescriptor.encoded(buffer);
      final ui.Codec codec = await descriptor.instantiateCodec(targetWidth: 64);
      final ui.FrameInfo frame = await codec.getNextFrame();
      frame.image.dispose();
      codec.dispose();
      descriptor.dispose();
      buffer.dispose();
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> close() {
    _timer?.cancel();
    _driveTimer?.cancel();
    return super.close();
  }
}
