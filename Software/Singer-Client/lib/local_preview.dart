import 'live_tap.dart';
import 'spatial_light_plan.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'model/client_state.dart';

/// A separate native engine namespace. Never sends OSC or writes the live mix.
class PreviewAudioBackend {
  const PreviewAudioBackend();
  static const _channel = MethodChannel('ai.keex.flashlights/audioNative');

  Future<dynamic> call(String method, [Map<String, dynamic>? args]) =>
      _channel.invokeMethod<dynamic>('preview/$method', args);

  Future<void> prepare(
    List<String> primers,
    Map<String, String> clips,
    Map<String, String> primerHashes,
    AssetBundle bundle, {
    required bool Function() isCurrent,
  }) async {
    void check() {
      if (!isCurrent()) throw StateError("Preview preparation cancelled.");
    }

    for (final entry in primerHashes.entries) {
      check();
      final bytes = await bundle.load(entry.key);
      if (sha256
              .convert(
                bytes.buffer.asUint8List(
                  bytes.offsetInBytes,
                  bytes.lengthInBytes,
                ),
              )
              .toString() !=
          entry.value) {
        throw StateError('Preview audio checksum does not match.');
      }
    }
    void validate(dynamic result, List<String> requested) {
      if (result is! Map ||
          result['status'] != 'ready' ||
          result['count'] != requested.length ||
          result['assets'] is! List ||
          !(result['assets'] as List).toSet().containsAll(requested)) {
        throw StateError('Preview audio could not be prepared.');
      }
    }

    check();
    validate(
      await call('initializePrimerLibrary', {
        'assets': primers,
        'canonical': primers.map((p) => p.split('/').last).toList(),
      }),
      primers,
    );
    check();
    validate(
      await call('initializeElectronicsLibrary', {
        'assets': clips.keys.toList(),
        'hashes': clips,
      }),
      clips.keys.toList(),
    );
    check();
    validate(
      await call('prepareElectronicsWindow', {'assets': clips.keys.toList()}),
      clips.keys.toList(),
    );
  }

  Future<void> mix(Map<String, double> levels) async {
    if (await call('setPerformanceMix', {
          'master': 1.0,
          'reference': 0.0,
          'strings': 0.0,
          ...levels,
        }) !=
        true) {
      throw StateError('Preview levels could not be applied.');
    }
  }

  Future<void> playClip(String file, double delay, double offset) async {
    final reply = await call('playEventClip', {
      'assetKey': file,
      'volume': 1.0,
      'startDelayMs': (delay * 1000).round(),
      'offsetSeconds': offset,
    });
    _validatePlay(reply);
  }

  Future<void> playPrimer(String file, double delay) async {
    _validatePlay(
      await call('playPrimerTone', {
        'fileName': file,
        'volume': 1.0,
        'delaySeconds': delay,
      }),
    );
  }

  void _validatePlay(dynamic reply) {
    if (reply is! Map ||
        reply['mode'] == 'failed' ||
        reply['status'] == 'failed' ||
        reply['error'] != null) {
      throw StateError('Preview playback was not available.');
    }
  }

  Future<void> stop() async {
    await call('stopPrimerTone');
  }
}

/// Local audition timeline and levels, independent of every live transport state.
class LocalPreviewController extends ChangeNotifier {
  LocalPreviewController({
    required this.state,
    this.backend = const PreviewAudioBackend(),
    AssetBundle? bundle,
  }) : bundle = bundle ?? rootBundle;
  static final instance = LocalPreviewController(state: client);
  final ClientState state;
  final PreviewAudioBackend backend;
  final AssetBundle bundle;
  Future<void> Function()? drainVisualization;
  bool get visualizationActive => playing && available;
  double get playbackPosition =>
      position +
      (playing
          ? (_clock.elapsedMicroseconds / 1000000 - _startDelayRemaining).clamp(
              0.0,
              double.infinity,
            )
          : 0);
  final Map<String, double> _levels = {
    'primers': 1.0,
    'cantamus': .35,
    'electronics': .20,
    'metronome': 1.0,
    'reference': 0.0,
  };
  Map<String, double> get levels => Map.unmodifiable(_levels);
  bool playing = false, preparing = false;
  bool _liveOwned = false, _foreground = true, _nativeTouched = false;
  int _generation = 0;
  double position = 0;
  String? error;
  Set<String>? _components;
  bool componentAvailable(String key) => _components?.contains(key) ?? true;
  String? get availabilityNote => _components == null
      ? null
      : !_components!.contains("primers")
      ? "This part has no primer tones. Preview levels only."
      : !_components!.contains("electronics")
      ? "No supporting electronics on this route. Preview levels only."
      : null;
  double _startDelayRemaining = 0;
  final _clock = Stopwatch();
  final List<Timer> _timers = [];
  Map<String, dynamic>? _package;
  String? _identity;
  Map<String, String>? _controllerRoute;
  SpatialLightPlan? spatialLightPlan;
  String? spatialLightLane;

  Future<void> invalidateControllerRoute() async {
    _controllerRoute = null;
    spatialLightPlan = null;
    spatialLightLane = null;
    await stop(reset: true);
  }

  Future<void>? _stopPending;
  Future<void>? _visualStopPending;

  bool get available =>
      !_liveOwned &&
      _foreground &&
      !state.stopped.value &&
      !state.testMode.value &&
      !state.audioPlaying.value &&
      !state.flashOn.value &&
      state.preparation.value.status != 'ready';

  void rememberControllerRoute({
    required String seat,
    required String lane,
    required String route,
    SpatialLightPlan? lightPlan,
    String? lightLane,
  }) {
    spatialLightPlan = lightPlan;
    spatialLightLane = lightLane;
    _controllerRoute = {
      'seat': seat,
      'lane': lane,
      'route': route,
      'identityPart': state.singerPart.value,
    };
    notifyListeners();
  }

  Future<void> setLevel(String component, double value) async {
    if (!_levels.containsKey(component) || !value.isFinite) return;
    _levels[component] = value.clamp(0.0, 1.0);
    notifyListeners();
    if (playing) {
      final token = _generation;
      try {
        await backend.mix(Map.of(_levels));
      } catch (_) {
        if (token == _generation) await _fail();
      }
    }
  }

  Future<void> takeLiveControl() async {
    if (_liveOwned && !playing && !preparing) {
      await _stopPending;
      await _visualStopPending;
      return;
    }
    _liveOwned = true;
    await stop(reset: true);
  }

  void releaseLiveControl() {
    _liveOwned = false;
    notifyListeners();
  }

  Future<void> setForeground(bool value) async {
    _foreground = value;
    if (!value) {
      try {
        await stop(reset: true);
      } catch (_) {
        /* stop error stays visible */
      }
    }
    notifyListeners();
  }

  Future<void> stop({bool reset = false}) {
    _generation++;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    if (playing) {
      position += (_clock.elapsedMicroseconds / 1000000 - _startDelayRemaining)
          .clamp(0.0, double.infinity);
    }
    _clock.stop();
    _clock.reset();
    playing = preparing = false;
    final visualDrain = drainVisualization?.call();
    if (visualDrain != null) _visualStopPending = visualDrain;
    if (reset) {
      position = 0;
      _identity = null;
      _components = null;
    }
    // Every operation is cancelled before awaiting native work. Repeated STOPs
    // share the pending drain so a new Play cannot overtake it.
    if (_nativeTouched) {
      _nativeTouched = false;
      _stopPending = (_stopPending ?? Future<void>.value())
          .catchError((Object _) {})
          .then((_) => backend.stop())
          .catchError((Object failure) {
            _nativeTouched = true;
            error =
                'Could not stop preview. Use Stop this phone or ask the operator.';
            notifyListeners();
            throw failure;
          });
    }
    notifyListeners();
    return Future.wait<void>([
      _stopPending ?? Future<void>.value(),
      if (_visualStopPending != null) _visualStopPending!,
    ]);
  }

  Future<void> _fail() async {
    error = 'Preview unavailable. Please try again or ask the operator.';
    try {
      await stop();
    } catch (_) {
      /* keep the failure visible */
    }
  }

  double get duration => (_package?['duration'] as num?)?.toDouble() ?? 0;

  Future<void> seek(double seconds) async {
    if (!available || !seconds.isFinite) return;
    final resume = playing;
    final stopped = stop();
    final token = _generation;
    try {
      await stopped;
      if (token != _generation || !available) return;
      _package ??= Map<String, dynamic>.from(
        jsonDecode(
              await bundle.loadString(
                Platform.isAndroid
                    ? 'assets/beat_transport_android.json'
                    : 'assets/beat_transport.json',
              ),
            )
            as Map,
      );
      if (token != _generation || !available) return;
      position = seconds.clamp(0.0, duration);
      notifyListeners();
      if (resume && position < duration) await toggle();
    } catch (_) {
      if (token == _generation) await _fail();
    }
  }

  Future<void> seekEnd() async {
    if (!available) return;
    await seek(double.maxFinite);
  }

  Future<void> toggle() async {
    LiveTapController.instance.requireLegacyOutput();
    if (playing || preparing) {
      await stop();
      return;
    }
    if (!available) return;
    final token = ++_generation;
    bool current() => token == _generation && available;
    preparing = true;
    error = null;
    notifyListeners();
    try {
      await _stopPending;
      _package ??= Map<String, dynamic>.from(
        jsonDecode(
              await bundle.loadString(
                Platform.isAndroid
                    ? 'assets/beat_transport_android.json'
                    : 'assets/beat_transport.json',
              ),
            )
            as Map,
      );
      if (!current()) return;
      final package = _package!;
      final seat = state.claimedSeat.value.isNotEmpty
          ? state.claimedSeat.value
          : state.singerSeat.value;
      final seatData = (package['seats'] as Map)[seat];
      final controllerRoute =
          _controllerRoute?['seat'] == seat &&
              _controllerRoute?['identityPart'] == state.singerPart.value
          ? _controllerRoute
          : null;
      final lane = controllerRoute?['lane'] ?? state.singerPart.value;
      final route =
          controllerRoute?['route'] ??
          (seatData is Map ? seatData['electronics'] as String? : null);
      final stems = package['stems'] as Map;
      if (seatData is! Map ||
          stems[lane] is! Map ||
          !['left', 'stereo', 'right', 'off'].contains(route)) {
        error = 'Choose your name and voice part, then save to preview.';
        preparing = false;
        notifyListeners();
        return;
      }
      final identity = '$seat/$lane/$route';
      if ((_identity != null && _identity != identity) ||
          position >= (package['duration'] as num).toDouble()) {
        position = 0;
      }
      _identity = identity;
      final clips = <Map>[
        if (route != 'off') (package['audio'] as Map)[route] as Map,
        stems[lane] as Map,
        stems['metronome'] as Map,
        stems['reference'] as Map,
      ];
      final attacks = (package['attacks'] as List)
          .cast<Map>()
          .where((a) => a['lane'] == lane)
          .toList();
      _components = {
        'cantamus',
        'metronome',
        'reference',
        if (attacks.isNotEmpty) 'primers',
        if (route != 'off') 'electronics',
      };
      final primers = attacks
          .map((a) => 'available-sounds/primerTones/${a['normal']}')
          .toSet()
          .toList();
      final manifest =
          jsonDecode(await bundle.loadString('assets/primer_banks.json'))
              as Map;
      final hashes = manifest['assets'] as Map;
      if (!current()) return;
      _nativeTouched = true;
      await backend.prepare(
        primers,
        {
          for (final clip in clips)
            clip['file'] as String: clip['sha256'] as String,
        },
        {for (final file in primers) file: hashes[file] as String},
        bundle,
        isCurrent: current,
      );
      if (!current()) return;
      await backend.mix(Map.of(_levels));
      if (!current()) return;
      final clock = Stopwatch()..start();
      const lead = .35;
      for (final clip in clips) {
        if (!current()) return;
        final origin = (clip['offsetSeconds'] as num? ?? 0).toDouble();
        await backend.playClip(
          clip['file'] as String,
          (lead +
                  (origin - position).clamp(0.0, double.infinity) -
                  clock.elapsedMicroseconds / 1000000)
              .clamp(0.0, double.infinity),
          (position - origin).clamp(0.0, double.infinity),
        );
      }
      if (!current()) return;
      for (final attack in attacks) {
        final at = (attack['seconds'] as num).toDouble();
        if (at < position) continue; // Never replay missed attacks after Pause.
        final target = lead + at - position;
        final wake = (target - .2 - clock.elapsedMicroseconds / 1000000).clamp(
          0.0,
          double.infinity,
        );
        _timers.add(
          Timer(Duration(microseconds: (wake * 1000000).round()), () async {
            if (!current()) return;
            final remaining = target - clock.elapsedMicroseconds / 1000000;
            if (remaining <= 0) return;
            try {
              await backend.playPrimer(attack['normal'] as String, remaining);
            } catch (_) {
              if (current()) await _fail();
            }
          }),
        );
      }
      _timers.add(
        Timer(
          Duration(
            microseconds:
                ((lead + (package['duration'] as num) - position) * 1000000)
                    .round(),
          ),
          () {
            if (current()) {
              unawaited(stop(reset: true).catchError((Object _) {}));
            }
          },
        ),
      );
      preparing = false;
      playing = true;
      _startDelayRemaining = (lead - clock.elapsedMicroseconds / 1000000).clamp(
        0.0,
        double.infinity,
      );
      _clock.start();
      notifyListeners();
    } catch (_) {
      if (token == _generation) await _fail();
    }
  }
}
