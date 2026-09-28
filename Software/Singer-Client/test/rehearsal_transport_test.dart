import 'package:flutter_test/flutter_test.dart';
import 'package:flashlights_client/model/rehearsal_transport.dart';

void main() {
  test('restart seeks electronics and excludes all elapsed primer attacks', () {
    final plan = RehearsalRestartPlan(
      positionSeconds: 10,
      durationSeconds: 20,
      attacks: const [
        RehearsalAttack(9.99, 'old', 'alto'),
        RehearsalAttack(10, 'now', 'alto'),
        RehearsalAttack(15, 'later', 'alto'),
      ],
      lights: const [RehearsalLight(8, 12, .6), RehearsalLight(15, 17, 1)],
    );
    expect(plan.electronicsOffsetSeconds, 10);
    expect(plan.futureAttacks.map((a) => a.sample), ['now', 'later']);
    expect(plan.delayFor(15), 5);
    expect(plan.initialLightLevel, .6);
    expect(plan.remainingSeconds, 10);
  });
  test('a light ending at the restart is off', () {
    final plan = RehearsalRestartPlan(
      positionSeconds: 10,
      durationSeconds: 20,
      attacks: [],
      lights: const [RehearsalLight(8, 10, 1)],
    );
    expect(plan.initialLightLevel, 0);
  });
  test('invalid positions are rejected rather than silently clamped', () {
    for (final position in [double.nan, double.infinity, -1.0, 20.0]) {
      expect(
        () => RehearsalRestartPlan(
          positionSeconds: position,
          durationSeconds: 20,
          attacks: [],
          lights: [],
        ),
        throwsArgumentError,
      );
    }
  });
}
