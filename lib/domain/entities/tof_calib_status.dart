import 'dart:ui';

/// The ToF sensor's calibration status (event_type "calib_status" on
/// beta/tof/objects), sent about every 300ms from a cal_restart until the
/// calibration's set_roi.
///
/// - [isReady]: false while the sensor is still capturing the empty-table
///   background reference (nothing may be on the table then), with
///   [progress] 0..1. A cup placed during that capture becomes part of the
///   "empty" reference and is never detected at that spot afterwards.
/// - [flipped]: whether the sensor currently rotates its image 180°.
/// - [objects]: raw sensor positions of everything detected right now,
///   empty included — calibration-mode object_update frames are only sent
///   when the object count changes and never when it drops to zero, so they
///   can't show that a cup was removed.
/// - [requestId]: echoes the cal_restart that started this cycle.
class TofCalibStatus {
  final int requestId;
  final bool isReady;
  final double progress;
  final bool flipped;
  final List<Offset> objects;

  const TofCalibStatus({
    required this.requestId,
    required this.isReady,
    required this.progress,
    required this.flipped,
    required this.objects,
  });

  factory TofCalibStatus.fromJson(Map<String, dynamic> json) {
    final List<dynamic> list = json['objects'] as List? ?? const [];
    return TofCalibStatus(
      requestId: (json['request_id'] as num?)?.toInt() ?? 0,
      isReady: json['state'] == 'ready',
      progress: ((json['progress'] as num?)?.toDouble() ?? 0.0).clamp(0.0, 1.0),
      flipped: json['flipped'] == true,
      objects: list
          .whereType<Map<String, dynamic>>()
          .map((o) => Offset(
                (o['x'] as num?)?.toDouble() ?? 0.0,
                (o['y'] as num?)?.toDouble() ?? 0.0,
              ))
          .toList(),
    );
  }
}
