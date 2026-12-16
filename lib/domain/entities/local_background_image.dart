/// The background image the store put in the device's background folder
/// (see AppConstants.localBackgroundFolder).
///
/// [modifiedAt] and [size] tell a replaced file with the same name apart, so
/// the screen reloads it.
class LocalBackgroundImage {
  const LocalBackgroundImage({
    required this.path,
    required this.modifiedAt,
    required this.size,
  });

  final String path;
  final DateTime modifiedAt;
  final int size;

  @override
  bool operator ==(Object other) =>
      other is LocalBackgroundImage &&
      other.path == path &&
      other.modifiedAt == modifiedAt &&
      other.size == size;

  @override
  int get hashCode => Object.hash(path, modifiedAt, size);
}
