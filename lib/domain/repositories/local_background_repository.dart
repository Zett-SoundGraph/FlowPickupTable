import 'package:pickup_table/domain/entities/local_background_image.dart';

/// The background image shown instead of the built-in background: one the
/// store puts on the device by hand (USB drive and the Files app), else the
/// copy of the Google Drive image.
abstract interface class LocalBackgroundRepository {
  /// Creates the background folder when it is missing, so staff can find it.
  /// Best effort: a failure is ignored.
  Future<void> ensureFolder();

  /// The image to show: the first image file by name in the folder, else
  /// the Drive copy, else `null`.
  Future<LocalBackgroundImage?> find();

  /// Downloads the Drive image again when it changed. Errors keep the copy.
  Future<void> syncFromDrive();
}
