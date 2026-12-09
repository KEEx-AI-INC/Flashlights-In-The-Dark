import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

class LiveTapScorePosition {
  const LiveTapScorePosition(this.measure, this.beat, this.meter, this.seconds);
  final int measure, beat;
  final String meter;
  final double seconds;
}

/// Display-only mapping of observed native audio source time to authored beats.
class LiveTapScoreMap {
  LiveTapScoreMap(this.beats, this.endSeconds);
  final List<LiveTapScorePosition> beats;
  final double endSeconds;
  static Future<LiveTapScoreMap> load() async {
    final data = await rootBundle.load('assets/live_tap_score_positions.json');
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    if (sha256.convert(bytes).toString() !=
        '4a5b69a22962c631e63957d56c0ffc93f7926f5e70ad9b687239738887c1f98a') {
      throw const FormatException('Score position resource changed');
    }
    return LiveTapScoreMap.fromJson(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
  }
  factory LiveTapScoreMap.fromJson(Map<String, dynamic> json) {
    final rows = json['beats'] as List;
    final beats = rows.map((dynamic row) => LiveTapScorePosition(
      row['measure'] as int, row['beat'] as int, row['meter'] as String,
      (row['seconds'] as num).toDouble(),
    )).toList(growable: false);
    final end = (json['scoreEndSeconds'] as num).toDouble();
    if (beats.isEmpty || !end.isFinite || end <= beats.last.seconds) {
      throw const FormatException('Invalid score position bounds');
    }
    for (var i = 0; i < beats.length; i++) {
      final b = beats[i];
      if (!b.seconds.isFinite || b.seconds < 0 || b.measure < 1 || b.beat < 1 ||
          (i > 0 && b.seconds <= beats[i-1].seconds)) {
        throw const FormatException('Invalid authored beat sequence');
      }
    }
    return LiveTapScoreMap(beats, end);
  }
  LiveTapScorePosition? at(double seconds) {
    if (!seconds.isFinite || seconds < beats.first.seconds) return null;
    var low = 0, high = beats.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (beats[mid].seconds <= seconds) { low = mid + 1; } else { high = mid; }
    }
    return beats[low - 1];
  }
}
