import 'dart:async';
import 'live_tap_score_position.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The December package does not contain the Live Tap audio bank. Disable
/// support even if an engineering build define leaks into this build.
const experimentalLiveTapEnabled = false;

/// Exclusive output ownership. STOP does not silently return to fixed tempo.
/// A fresh authorized conductor offer is required after every safety stop.
class LiveTapController extends ChangeNotifier {
  LiveTapController({MethodChannel? channel, bool? supported})
    : _channel = channel ?? const MethodChannel('ai.keex.flashlights/liveTap'),
      supported =
          supported ??
          (experimentalLiveTapEnabled &&
              !kIsWeb &&
              defaultTargetPlatform == TargetPlatform.iOS);

  static final instance = LiveTapController();
  final MethodChannel _channel;
  final bool supported;
  bool _ownsOutput = false;
  bool get ownsOutput => _ownsOutput;
  String status = 'Starting · select your name';
  bool _bootstrapReady = false;
  bool _foreground = true;
  bool _automatic = true;
  bool _identityChanging = false;
  bool _offerBusy = false;
  bool monitorVisible = false;
  bool monitorStopped = false;
  bool _monitorTerminal = false;
  String monitorLabel = 'Connecting · not prepared';
  String? _monitorOffer, _monitorSession, _monitorRun;
  int? _monitorEpoch;
  int _monitorSequence = -1;
  String? _monitorPhase;
  LiveTapScoreMap? _scoreMap;
  LiveTapScorePosition? monitorPosition;
  bool monitorPositionFresh = false;
  bool monitorTail = false;
  bool monitorCompleted = false;
  final Stopwatch _positionAge = Stopwatch();
  Timer? _positionTimer;
  void _clearPosition() {
    monitorPosition = null; monitorPositionFresh = false; monitorTail = false;
    _positionAge.stop(); _positionTimer?.cancel(); _positionTimer = null;
  }
  void _receivePosition(double seconds) {
    monitorPosition = _scoreMap?.at(seconds);
    monitorPositionFresh = _scoreMap != null;
    _positionAge..reset()..start();
    _positionTimer ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!_monitorTerminal && monitorPositionFresh && _positionAge.elapsedMilliseconds > 500) {
        monitorPositionFresh = false; monitorPosition = null;
        monitorLabel = 'Waiting for playback position'; notifyListeners();
      }
    });
  }
  @override
  void dispose() { _positionTimer?.cancel(); super.dispose(); }

  void dismissMonitor() {
    if (monitorStopped) { monitorVisible = false; notifyListeners(); }
  }

  final Set<String> _consumedOffers = {};

  Future<void>? _startupEntry;
  Future<void> bootstrapCompleted() async {
    if (supported) {
      try { _scoreMap ??= await LiveTapScoreMap.load(); } catch (_) {
        // Display failure never substitutes estimated position or grants output.
        _scoreMap = null;
      }
    }
    if (supported && _automatic && _foreground) {
      final entry = _localEntry;
      if (entry == null) throw StateError('Startup handover unavailable');
      final pending = entry();
      _startupEntry = pending;
      try {
        await pending;
      } finally {
        // Native bootstrap has completed even if a genuine startup STOP
        // cancelled this handover. Only a later fresh offer may try again.
        _bootstrapReady = true;
        _startupEntry = null;
      }
    } else {
      _bootstrapReady = true;
    }
  }

  Future<void> setForeground(bool value) async {
    _foreground = value;
    if (!value) await stop('App left foreground');
    // Returning never prepares, reconnects an old offer, or starts sound.
  }

  Future<void> beginIdentityChange() async {
    _identityChanging = true;
    await stop('Singer selection changed');
  }

  void identitySaved() {
    _identityChanging = false;
    status = 'Name saved · waiting for the conductor';
    notifyListeners();
  }

  Future<void> acceptAuthorizedOffer(String host, Map<String, dynamic> offer,
      {required bool Function() admissionCurrent}) async {
    final startup = _startupEntry;
    if (startup != null) {
      final before = _generation;
      try { await startup; } catch (_) { /* Fresh offer still needs its own entry. */ }
      if (before != _generation) throw StateError('Invitation cancelled during startup');
    }
    bool eligible() => supported && _automatic && _bootstrapReady &&
        _foreground && !_identityChanging && admissionCurrent();
    final id = offer['offerID'];
    if (!eligible() || _offerBusy || id is! String || id.isEmpty ||
        _consumedOffers.contains(id) || _consumedOffers.length >= 2048) {
      throw StateError('A fresh invitation for your current name is required');
    }
    _consumedOffers.add(id); // Also retained natively; never cleared by STOP.
    _offerBusy = true;
    final token = _generation + 1;
    try {
      final entry = _localEntry;
      if (entry == null) throw StateError('Startup handover unavailable');
      // enter increments this generation before its first await. STOP/name/
      // session changes during either native await invalidate the continuation.
      await entry();
      if (!eligible() || token != _generation) throw StateError('Invitation cancelled');
      _monitorOffer = id.toLowerCase();
      _monitorSession = (offer['sessionID'] as String).toLowerCase();
      _monitorRun = null; _monitorEpoch = null; _monitorSequence = -1;
      _monitorPhase = null;
      _clearPosition(); monitorCompleted = false;
      _monitorTerminal = false; monitorStopped = false;
      monitorLabel = 'Connecting · not prepared';
      status = 'Connecting · preparation is silent';
      notifyListeners();
      await _channel.invokeMethod<void>('offer', {'host': host, 'offer': offer, 'generation': _generation});
      if (!eligible() || token != _generation) {
        await stop('Invitation changed during connection');
        throw StateError('Invitation cancelled');
      }
    } catch (_) {
      // A late failure must never overwrite STOP, a new identity or session.
      if (token == _generation && eligible() && _ownsOutput) {
        status = 'Connection failed · ask the conductor to prepare again';
        monitorLabel = 'Connection failed · playback not resumed';
        _monitorTerminal = true;
        notifyListeners();
      }
      rethrow;
    } finally {
      _offerBusy = false;
    }
  }

  int _generation = 0;
  Future<void> Function()? _localEntry;
  Map<String, Object> Function()? _localAdmissionStatus;

  /// Explicit local entry, shared by the performer UI and native hosted checks.
  /// Registration does not take output ownership, connect, or arm playback.
  void registerLocalEntry(
    Future<void> Function() entry, {
    Map<String, Object> Function()? admissionStatus,
  }) {
    _localEntry = entry;
    _localAdmissionStatus = admissionStatus;
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method == 'localAdmissionStatus') {
      final read = _localAdmissionStatus;
      if (read == null) {
        throw PlatformException(code: 'LOCAL_ADMISSION_NOT_READY');
      }
      return read();
    }
    if (call.method == 'requestLocalEntry') {
      final entry = _localEntry;
      if (entry == null) {
        throw PlatformException(code: 'LOCAL_ENTRY_NOT_READY');
      }
      await entry();
      if (!_ownsOutput) {
        throw PlatformException(code: 'LOCAL_ENTRY_NOT_OWNED');
      }
      return <String, Object>{'ownsOutput': true};
    }
    if (call.method == 'monitor' && call.arguments is Map && _ownsOutput && _foreground) {
      final event = call.arguments as Map;
      final sequence = event['sequence'];
      if (_monitorTerminal || event['generation'] != _generation ||
          sequence is! int || sequence <= _monitorSequence ||
          event['offer'] is! String || event['session'] is! String ||
          (event['offer'] as String).toLowerCase() != _monitorOffer ||
          (event['session'] as String).toLowerCase() != _monitorSession) { return null; }
      final phase = event['phase'];
      if (!['connected', 'preparing', 'ready', 'scheduled', 'playing', 'tail', 'completed', 'held'].contains(phase)) return null;
      // UI state transitions do not grant playback permission. Reordered,
      // duplicate relationship and post-terminal positives cannot downgrade or
      // resurrect readiness. A fresh offer resets the phase under a new generation.
      final legal = switch (phase) {
        'connected' => _monitorPhase == null,
        'preparing' => _monitorPhase == 'connected',
        'ready' => _monitorPhase == 'preparing',
        'scheduled' => _monitorPhase == 'ready',
        'playing' => _monitorPhase == 'scheduled' || _monitorPhase == 'playing',
        'tail' => _monitorPhase == 'playing' || _monitorPhase == 'tail' || _monitorPhase == 'scheduled',
        'completed' => _monitorPhase == 'tail' || _monitorPhase == 'playing' || _monitorPhase == 'scheduled',
        'held' => true,
        _ => false,
      };
      if (!legal) return null;
      if (phase != 'connected' && phase != 'held') {
        final run = event['run'], epoch = event['epoch'];
        if (run is! String || run.isEmpty || epoch is! int || epoch <= 0) return null;
        if (_monitorRun == null) {
          if (phase != 'preparing') return null;
          _monitorRun = run; _monitorEpoch = epoch;
        } else if (_monitorRun != run || _monitorEpoch != epoch) { return null; }
      }
      if (phase == 'playing' || phase == 'tail') {
        final source = event['sourceSeconds'], age = event['sampleAgeSeconds'];
        if (source is! num || !source.isFinite || source < 0 || source > 442 ||
            age is! num || !age.isFinite || age < 0 || age > 0.050) { return null; }
        _receivePosition(source.toDouble());
        monitorTail = phase == 'tail';
      }
      _monitorSequence = sequence;
      _monitorPhase = phase as String;
      // Only the admitted native hello may first surface the monitor.
      if (phase == 'connected') monitorVisible = true;
      monitorLabel = switch (phase) {
        'connected' => 'Controller relationship established · waiting for preparation',
        'preparing' => 'Preparing silently',
        'ready' => 'Ready · waiting for the conductor',
        'scheduled' => 'Starting with the conductor',
        'playing' => monitorPosition == null ? 'Lead-in' : 'Following the conductor',
        'tail' => 'Final sound · let it finish',
        'completed' => 'Performance complete',
        _ => 'Held · outputs not confirmed; stop this phone',
      };
      if (phase == 'completed') {
        monitorCompleted = true; monitorStopped = true; _monitorTerminal = true;
        _positionTimer?.cancel(); _positionTimer = null; _positionAge.stop();
      }
      if (phase == 'held') { _monitorTerminal = true; _clearPosition(); }
      notifyListeners(); return null;
    }
    if (call.method == 'status'  && call.arguments is Map && _ownsOutput && _foreground) {
      final value = call.arguments as Map;
      if (value['generation'] != _generation || value['text'] is! String) return null;
      status = value['text'] as String;
      notifyListeners();
    }
    return null;
  }

  void requireLegacyOutput() {
    if (_ownsOutput) {
      throw StateError(
        'Live Tap owns this phone. Stop and exit Live Tap first.',
      );
    }
  }

  Future<void> enter({required Future<void> Function() stopExisting}) async {
    if (!supported) {
      throw UnsupportedError(
        'Live Tap is not enabled in this build. Fixed Tempo remains available.',
      );
    }
    final freshModeEntry = !_ownsOutput;
    _automatic = true;
    final token = ++_generation;
    _ownsOutput = true;
    status = 'Stopping existing outputs';
    notifyListeners();
    try {
      await stopExisting();
      if (token != _generation) throw StateError('Live Tap entry cancelled');
      await _channel.invokeMethod<void>('enter');
      if (token != _generation) {
        await _channel.invokeMethod<void>('stop', {
          'reason': 'Entry cancelled',
        });
        throw StateError('Live Tap entry cancelled');
      }
      if (freshModeEntry) {
        monitorVisible = false;
        _monitorPhase = null;
        _monitorSequence = -1;
      }
      status = 'Select your name · waiting for the conductor';
      notifyListeners();
    } catch (_) {
      if (token == _generation) {
        status = 'Stopped safely. Exit Live Tap to use fixed tempo.';
        notifyListeners();
      }
      rethrow;
    }
  }

  Future<void> acceptOffer(String host, Map<String, dynamic> offer) async {
    if (!_ownsOutput) {
      throw StateError(
        'Enter Live Tap locally before accepting a controller offer',
      );
    }
    _channel.setMethodCallHandler(_handleNativeCall);
    await _channel.invokeMethod<void>('offer', {'host': host, 'offer': offer, 'generation': _generation});
    status = 'Connecting to assigned controller';
    notifyListeners();
  }

  Future<void> arm() async {
    if (!_ownsOutput) throw StateError('Enter Live Tap first');
    await _channel.invokeMethod<void>('arm');
  }

  Future<void> setMix(Map<String, double> levels) async {
    if (!_ownsOutput) return;
    if (await _channel.invokeMethod<bool>('mix', levels) != true) {
      throw StateError('Live Tap mixer update failed');
    }
  }

  Future<void> stop(String reason) async {
    final token = ++_generation;
    _monitorTerminal = true; monitorStopped = false; _clearPosition();
    if (!_ownsOutput) return;
    status = monitorLabel = 'Stopping · confirmation pending';
    notifyListeners();
    try {
      await _channel.invokeMethod<void>('stop', {'reason': reason});
      if (token != _generation) return;
      monitorStopped = true;
      status = monitorLabel = 'Phone stopped';
    } catch (_) {
      if (token == _generation) {
        status = monitorLabel = 'Stop not confirmed · check this phone';
      }
      rethrow;
    } finally { if (token == _generation) notifyListeners(); }
  }

  Future<void> exit() async {
    _automatic = false;
    if (!_ownsOutput) return;
    final token = _generation + 1;
    await stop('Returning to fixed tempo');
    if (token != _generation || !monitorStopped) return;
    try {
      await _channel.invokeMethod<void>('exit');
      if (token != _generation) return;
      _ownsOutput = false;
      // Both native STOP and exit blackout checks succeeded. A later explicit
      // mode entry must earn a new admitted hello before displaying darkness.
      monitorVisible = false;
      _monitorPhase = null;
      _monitorSequence = -1;
      status = 'Fixed tempo. Prepare a fresh run on the Mac.';
    } catch (_) {
      if (token == _generation) {
        monitorStopped = false;
        status = monitorLabel = 'Exit stop not confirmed · check this phone';
      }
      rethrow;
    } finally { if (token == _generation) notifyListeners(); }
  }
}
