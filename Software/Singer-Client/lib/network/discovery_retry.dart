import 'dart:async';
import 'package:flutter/foundation.dart';

/// Socket recovery only. This class has no admission or playback authority.
class DiscoveryRetry {
  DiscoveryRetry(this.bind, {this.delays = const [Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 4), Duration(seconds: 8)]});
  final Future<void> Function(bool Function() current) bind;
  final List<Duration> delays;
  final health = ValueNotifier<String>('Discovery stopped');
  int _epoch = 0, _failures = 0;
  Timer? _timer;
  Completer<void>? _pending;
  Future<void>? _inFlight;
  bool get active => _pending != null;

  Future<void> recover() {
    if (_pending != null) return _pending!.future;
    final pending = Completer<void>();
    _pending = pending;
    final epoch = ++_epoch;
    _failures = 0;
    void attempt() {
      if (epoch != _epoch) return;
      health.value = 'Discovery binding';
      final previous = _inFlight;
      final work = () async {
        if (previous != null) await previous;
        if (epoch != _epoch) return;
        try {
          await bind(() => epoch == _epoch);
          if (epoch != _epoch) return;
          health.value = 'Discovery listening · awaiting controller';
          _pending = null;
          pending.complete();
        } catch (_) {
          if (epoch != _epoch) return;
          final delay = delays[_failures.clamp(0, delays.length - 1)];
          _failures++;
          health.value = 'Discovery unavailable · retry $_failures in ${delay.inMilliseconds} ms';
          _timer = Timer(delay, attempt);
        }
      }();
      _inFlight = work;
    }
    attempt();
    return pending.future;
  }

  void received() {
    if (_pending == null && health.value.startsWith('Discovery listening')) {
      health.value = 'Discovery receiving · performance readiness separate';
    }
  }

  void cancel({String reason = 'Discovery stopped'}) {
    ++_epoch;
    _timer?.cancel(); _timer = null;
    final pending = _pending; _pending = null;
    // Completion is cancellation, not activation; callers must check their epoch.
    pending?.complete();
    health.value = reason;
  }
}
