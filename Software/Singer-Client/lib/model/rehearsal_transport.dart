/// A restart is a new run, never a replay of elapsed primer attacks.
/// Absolute score time is separate from the synchronized start deadline.
class RehearsalAttack {
  const RehearsalAttack(this.seconds, this.sample, this.lane);
  final double seconds;
  final String sample;
  final String lane;
}

class RehearsalLight {
  const RehearsalLight(this.start, this.end, this.level);
  final double start, end, level;
}

class RehearsalRestartPlan {
  RehearsalRestartPlan({
    required this.positionSeconds,
    required this.durationSeconds,
    required Iterable<RehearsalAttack> attacks,
    required Iterable<RehearsalLight> lights,
  }) {
    if (!positionSeconds.isFinite ||
        !durationSeconds.isFinite ||
        positionSeconds < 0 ||
        positionSeconds >= durationSeconds) {
      throw ArgumentError('Restart position must be inside the piece');
    }
    futureAttacks =
        attacks
            .where(
              (a) =>
                  a.seconds >= positionSeconds && a.seconds < durationSeconds,
            )
            .toList()
          ..sort((a, b) => a.seconds.compareTo(b.seconds));
    remainingLights =
        lights
            .where((l) => l.end > positionSeconds && l.start < durationSeconds)
            .toList()
          ..sort((a, b) => a.start.compareTo(b.start));
  }
  final double positionSeconds, durationSeconds;
  late final List<RehearsalAttack> futureAttacks;
  late final List<RehearsalLight> remainingLights;
  double get electronicsOffsetSeconds => positionSeconds;
  double get remainingSeconds => durationSeconds - positionSeconds;
  double delayFor(double scoreSeconds) =>
      (scoreSeconds - positionSeconds).clamp(0, remainingSeconds);
  double get initialLightLevel {
    final active = remainingLights.where(
      (l) => l.start <= positionSeconds && l.end > positionSeconds,
    );
    return active.isEmpty ? 0 : active.last.level;
  }
}
