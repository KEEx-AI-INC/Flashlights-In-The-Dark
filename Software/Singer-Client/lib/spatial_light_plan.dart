import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

/// Independent of musical voice, audio packages and physical column orientation.
/// The Mac explicitly selects a zone after the operator confirms orientation.
class SpatialLightPlan {
  SpatialLightPlan._(this.duration, this.lanes);
  static const version = 'spatial-light-lanes-1';
  static const asset = 'assets/spatial_light_lanes.json';
  static const hash =
      'ba234d41fd395b297ad5ef23a3824a26ff49d85de0194d0196bb4aecfcdbdeb4';
  final double duration;
  final List<Map<String, dynamic>> lanes;

  static Future<SpatialLightPlan> load(AssetBundle bundle) async {
    final data = await bundle.load(asset);
    return decode(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  static SpatialLightPlan decode(Uint8List bytes) {
    if (sha256.convert(bytes).toString() != hash) {
      throw StateError('Spatial light plan checksum mismatch');
    }
    final json = jsonDecode(utf8.decode(bytes)) as Map;
    final duration = (json['duration'] as num).toDouble();
    final raw = json['lanes'] as List;
    if (json['version'] != version ||
        json['direction'] != 'stage-right-to-stage-left' ||
        !duration.isFinite ||
        duration <= 0 ||
        raw.length != 6) {
      throw StateError('Invalid spatial light plan');
    }
    final lanes = <Map<String, dynamic>>[];
    for (var i = 0; i < 6; i++) {
      final lane = raw[i] as Map;
      if (lane['id'] != 'zone_${i + 1}') {
        throw StateError('Invalid spatial light lane order');
      }
      var previous = -1.0;
      final frames = <List<double>>[];
      for (final value in lane['frames'] as List) {
        final frame = value as List;
        final time = (frame[0] as num).toDouble();
        final level = (frame[1] as num).toDouble();
        if (frame.length != 2 ||
            !time.isFinite ||
            !level.isFinite ||
            time < 0 ||
            time <= previous ||
            time > duration ||
            level < 0 ||
            level > 1) {
          throw StateError('Invalid spatial light frame');
        }
        frames.add(List<double>.unmodifiable([time, level]));
        previous = time;
      }
      lanes.add(
        Map<String, dynamic>.unmodifiable({
          'id': lane['id'],
          'label': lane['label'],
          'frames': List<List<double>>.unmodifiable(frames),
        }),
      );
    }
    return SpatialLightPlan._(duration, List.unmodifiable(lanes));
  }

  /// Resolve once during prepare, then retain the immutable schedule for GO.
  /// Partial/unknown spatial requests never silently fall back to legacy lights.
  static Future<PreparedLights> resolve(
    Map<String, dynamic> request,
    List legacyFrames,
    AssetBundle bundle,
  ) async {
    final spatial = [
      'lightRouting',
      'lightLane',
      'lightPlanHash',
    ].any(request.containsKey);
    if (!spatial) return PreparedLights(legacyFrames, null, null);
    if (request['lightRouting'] != version) {
      throw StateError('Unsupported spatial light routing');
    }
    if (request['lightPlanHash'] != hash) {
      throw StateError('Spatial light plan mismatch');
    }
    final lane = request['lightLane'];
    if (lane != 'off' &&
        !List.generate(6, (i) => 'zone_${i + 1}').contains(lane)) {
      throw StateError('Invalid spatial light lane');
    }
    // Reserve/unknown seats and disabled lights must never get an active zone.
    final seat = request['seat'];
    final activeSeat =
        seat is String && RegExp(r'^r[1-4]c([1-9]|1[0-5])$').hasMatch(seat);
    if (lane != 'off' && (!activeSeat || request['lights'] == false)) {
      throw StateError('Spatial lights must be off for this seat');
    }
    final plan = await load(bundle);
    final frames =
        lane == 'off'
            ? const <List<double>>[]
            : plan.lanes.firstWhere((item) => item['id'] == lane)['frames']
                as List;
    return PreparedLights(frames, plan, lane as String);
  }

  /// Held brightness envelopes for the private scrolling picture only.
  List<Map<String, dynamic>> get visualLanes => [
    for (final lane in lanes)
      {
        'key': lane['id'],
        'label': 'Light ${(lane['id'] as String).split('_').last}',
        'spans': [
          for (var i = 0; i + 1 < (lane['frames'] as List).length; i++)
            if (lane['frames'][i][1] > 0)
              [
                lane['frames'][i][0],
                lane['frames'][i + 1][0],
                lane['frames'][i][1],
              ],
        ],
      },
  ];
}

class PreparedLights {
  const PreparedLights(this.frames, this.plan, this.lane);
  final List frames;
  final SpatialLightPlan? plan;
  final String? lane;
}
