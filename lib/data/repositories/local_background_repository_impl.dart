import 'dart:io';

import 'package:injectable/injectable.dart';

import 'package:pickup_table/core/constants/app_constants.dart';
import 'package:pickup_table/data/sources/local/local_background_source.dart';
import 'package:pickup_table/data/sources/remote/drive_background_source.dart';
import 'package:pickup_table/domain/entities/local_background_image.dart';
import 'package:pickup_table/domain/repositories/local_background_repository.dart';

@LazySingleton(as: LocalBackgroundRepository)
class LocalBackgroundRepositoryImpl implements LocalBackgroundRepository {
  final LocalBackgroundSource _source = LocalBackgroundSource();
  final DriveBackgroundSource _drive = DriveBackgroundSource();

  @override
  Future<void> ensureFolder() => _source.ensureFolder();

  /// 1. An image in the folder (put there by hand) wins.
  /// 2. Else the downloaded Drive image.
  @override
  Future<LocalBackgroundImage?> find() async {
    final LocalBackgroundImage? manual = await _source.find();
    if (manual != null) return manual;
    try {
      final File? file = await _drive.current();
      if (file == null) return null;
      final FileStat stat = await file.stat();
      return LocalBackgroundImage(
        path: file.path,
        modifiedAt: stat.modified,
        size: stat.size,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> syncFromDrive() async {
    if (AppConstants.backgroundDriveLink.isEmpty) return;
    await _drive.sync(AppConstants.backgroundDriveLink);
  }
}
