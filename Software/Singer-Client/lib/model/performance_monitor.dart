import 'dart:async';
import 'package:flutter/foundation.dart';

enum PhonePerformancePhase {
  idle,
  preparing,
  ready,
  scheduled,
  performing,
  stopping,
  stopped,
  cancelled,
  held,
  error,
}

/// Local observations only. Never claims ensemble readiness or audible output.
class PerformanceMonitor extends ChangeNotifier {
  PhonePerformancePhase phase = PhonePerformancePhase.idle;
  String run = '';
  int revision = 0;
  String detail = '';
  bool visible = false;
  DateTime? startsAt;
  Timer? _countdown;
  bool get countdownActive => _countdown?.isActive ?? false;
  bool get canDismiss =>
      ![
        PhonePerformancePhase.preparing,
        PhonePerformancePhase.stopping,
        PhonePerformancePhase.scheduled,
        PhonePerformancePhase.performing,
      ].contains(phase);
  int get remainingSeconds =>
      startsAt == null
          ? 0
          : (startsAt!.difference(DateTime.now()).inMilliseconds / 1000)
              .ceil()
              .clamp(0, 86400);

  void preparing(String id) {
    run = id;
    set(
      PhonePerformancePhase.preparing,
      'Checking the sound and light for this phone.',
    );
  }

  void prepared(String id) {
    if (run != id || phase != PhonePerformancePhase.preparing) return;
    set(
      PhonePerformancePhase.ready,
      'This phone is prepared. Waiting for a start cue from the Mac.',
    );
  }

  void scheduled(String id, Duration delay) {
    if (run != id) return;
    set(
      PhonePerformancePhase.scheduled,
      'A start cue was accepted by this phone.',
    );
    startsAt = DateTime.now().add(delay);
    _countdown = Timer.periodic(const Duration(seconds: 1), (_) {
      if (remainingSeconds == 0) {
        _countdown?.cancel();
        _countdown = null;
      }
      notifyListeners();
    });
    notifyListeners();
  }

  void performing(String id) {
    if (run != id || phase != PhonePerformancePhase.scheduled) return;
    set(
      PhonePerformancePhase.performing,
      'This phone’s cue schedule is running. Sound and light follow the Mac.',
    );
  }

  void set(PhonePerformancePhase value, String explanation) {
    _countdown?.cancel();
    _countdown = null;
    startsAt = null;
    revision++;
    phase = value;
    detail = explanation;
    visible = value != PhonePerformancePhase.idle;
    notifyListeners();
  }

  void stopped(String reason, {bool failed = false}) {
    if (phase == PhonePerformancePhase.idle) return;
    if (failed) {
      set(
        PhonePerformancePhase.error,
        'This phone could not confirm that every output stopped. Ask the operator to check it.',
      );
    } else if (reason.contains('timeout') ||
        reason.contains('Clock') ||
        reason.contains('foreground') ||
        reason == 'manual refresh') {
      set(
        PhonePerformancePhase.held,
        'This phone stopped its cues. Waiting for a fresh connection and preparation.',
      );
    } else if (reason.contains('assignment') ||
        reason == 'seat changed' ||
        reason == 'new session') {
      set(
        PhonePerformancePhase.cancelled,
        'The previous phone schedule was cancelled. Waiting for the Mac to prepare this phone again.',
      );
    } else {
      set(
        PhonePerformancePhase.stopped,
        'This phone’s outputs are stopped. The Mac controls what happens next.',
      );
    }
  }

  void dismiss() {
    if (canDismiss) {
      visible = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _countdown?.cancel();
    super.dispose();
  }
}
