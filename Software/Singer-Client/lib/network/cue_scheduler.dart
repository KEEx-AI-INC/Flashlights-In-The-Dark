import 'dart:async';

/// Timers use monotonic deadlines, and every discontinuity cancels the old work.
/// A panic remains latched across a reconnect to the same session.
class CueScheduler {
  CueScheduler({int Function()? monotonicMicroseconds})
    : _monotonicMicroseconds = monotonicMicroseconds ?? _clockMicros;

  static final Stopwatch _clock = Stopwatch()..start();
  static int _clockMicros() => _clock.elapsedMicroseconds;
  final int Function() _monotonicMicroseconds;
  final Set<Timer> _pending = <Timer>{};
  int generation = 0;
  String? sessionId;
  String? _stoppedSession;
  bool get stopped => _stoppedSession != null;
  int get pendingCount => _pending.length;

  void enterSession(String session) {
    if (sessionId == session) return;
    cancel();
    sessionId = session;
    if (_stoppedSession != session) _stoppedSession = null;
  }

  void cancel({bool latch = false}) {
    generation++;
    for (final timer in _pending) {
      timer.cancel();
    }
    _pending.clear();
    if (latch) _stoppedSession = sessionId ?? 'unpaired';
  }

  bool isCurrent(int token, String? session) =>
      !stopped && generation == token && sessionId == session;

  bool schedule(
    Duration delay,
    void Function() action, {
    Duration maximumLateness = const Duration(milliseconds: 250),
  }) {
    if (stopped || delay.isNegative) return false;
    final token = generation;
    final session = sessionId;
    final deadline = _monotonicMicroseconds() + delay.inMicroseconds;
    late final Timer timer;
    timer = Timer(delay, () {
      _pending.remove(timer);
      if (!isCurrent(token, session) ||
          _monotonicMicroseconds() - deadline >
              maximumLateness.inMicroseconds) {
        return;
      }
      action();
    });
    _pending.add(timer);
    return true;
  }
}
