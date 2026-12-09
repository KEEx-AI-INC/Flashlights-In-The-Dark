import 'live_tap.dart';
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'local_preview.dart';

/// Preload is explicit. Performance playback never waits for initialization.
class NativeAudio {
  NativeAudio._();
  static const MethodChannel _channel = MethodChannel(
    'ai.keex.flashlights/audioNative',
  );
  static Future<void>? _initialization;
  static Future<void> _preparationQueue = Future<void>.value();
  static bool _ready = false;
  static bool _primerReady = false;
  static Future<void>? _primerPreparation;
  static Set<String> _preparedPrimers = {};

  /// Explicitly decode and verify the complete short normal/dry banks before any audition.
  static Future<void> preparePrimers({bool standby = false}) async {
    if (!standby) await _claimLiveOutput();
    if (_primerReady) return Future<void>.value();
    return _primerPreparation ??= _preparePrimers().whenComplete(() {
      _primerPreparation = null;
    });
  }

  static Future<void> _preparePrimers() async {
    final generation = _playGeneration;
    await ensureInitialized();
    final manifest =
        jsonDecode(await rootBundle.loadString('assets/primer_banks.json'))
            as Map<String, dynamic>;
    final hashes = Map<String, String>.from(manifest['assets'] as Map);
    final lowest = manifest['lowestMidiNote'] as int;
    final highest = manifest['highestMidiNote'] as int;
    final offset = manifest['midiToSampleOffset'] as int;
    if (lowest != 37 || highest != 83 || offset != 36) {
      throw StateError(
        'The V36 score requires the validated MIDI 37–83 primer bank.',
      );
    }
    final expected = <String>[
      for (var note = lowest - offset; note <= highest - offset; note++)
        for (final suffix in ['', '_dry'])
          'available-sounds/primerTones/Short$note$suffix.mp3',
    ];
    if (manifest['schemaVersion'] != 1 ||
        hashes.length != expected.length ||
        expected.any((key) => !hashes.containsKey(key))) {
      throw StateError(
        'The complete validated normal/dry primer manifest is required.',
      );
    }
    for (final key in expected) {
      final bytes = await rootBundle.load(key);
      if (sha256
              .convert(
                bytes.buffer.asUint8List(
                  bytes.offsetInBytes,
                  bytes.lengthInBytes,
                ),
              )
              .toString() !=
          hashes[key]) {
        throw StateError('Primer checksum does not match: $key');
      }
      if (generation != _playGeneration) {
        throw StateError('Primer preparation was stopped.');
      }
    }
    final result = await _channel
        .invokeMapMethod<String, dynamic>('initializePrimerLibrary', {
          'assets': expected,
          'canonical': expected.map((key) => key.split('/').last).toList(),
          'requested': expected.length,
        });
    if (generation != _playGeneration) {
      throw StateError('Primer preparation was stopped.');
    }
    validatePreload(result, expected);
    _preparedPrimers = expected.map((key) => key.split('/').last).toSet();
    _primerReady = true;
  }

  static int _playGeneration = 0;
  static List<String> _requiredAssets = const [];
  static Map<String, String> _assetHashes = const {};
  static Set<String> _preparedAssets = <String>{};
  static Set<String> _preparedWindow = <String>{};
  static bool _windowReady = false;
  static Map<String, dynamic>? _lastInitSnapshot;
  static Object? _lastInitError;

  static bool get isReady => _ready;
  static bool get isWindowReady => _windowReady;
  static Map<String, dynamic>? get lastInitSnapshot => _lastInitSnapshot;
  static Object? get lastInitError => _lastInitError;

  static Future<void> prepareAssets(
    List<String> assets,
    Map<String, String> hashes, {
    bool standby = false,
  }) async {
    if (!standby) await _claimLiveOutput();
    final generation = _playGeneration;
    final operation = _preparationQueue.then((_) {
      if (generation != _playGeneration) {
        throw StateError('Queued audio preparation was stopped.');
      }
      return _prepareAssets(assets, hashes);
    });
    _preparationQueue = operation.catchError((Object _) {});
    return operation;
  }

  static Future<void> _prepareAssets(
    List<String> assets,
    Map<String, String> hashes,
  ) async {
    final sorted = assets.toSet().toList()..sort();
    if (listEquals(sorted, _requiredAssets) &&
        mapEquals(hashes, _assetHashes) &&
        _ready) {
      return;
    }
    if (_initialization != null) {
      try {
        await _initialization;
      } catch (_) {
        /* explicit retry below */
      }
    }
    _requiredAssets = sorted;
    _assetHashes = Map<String, String>.from(hashes);
    _ready = false;
    await ensureInitialized();
  }

  static Future<void> ensureInitialized() {
    if (_ready) return Future<void>.value();
    return _initialization ??= _initialize().whenComplete(() {
      _initialization = null;
    });
  }

  /// Missing, null, partial, and count-only replies cannot establish readiness.
  @visibleForTesting
  static void validatePreload(
    Map<String, dynamic>? reply,
    List<String> required,
  ) {
    final loaded = (reply?['assets'] as List?)?.whereType<String>().toSet();
    final count = reply?['count'];
    if (reply == null ||
        reply['status'] != 'ready' ||
        loaded == null ||
        count is! num ||
        count.toInt() != required.length ||
        required.any((asset) => !loaded.contains(asset)) ||
        (reply['missing'] is List && (reply['missing'] as List).isNotEmpty)) {
      throw PlatformException(
        code: 'PRELOAD_INCOMPLETE',
        message: 'Every required audio asset must be prepared.',
        details: reply,
      );
    }
  }

  static Future<void> _initialize() async {
    final generation = _playGeneration;
    _ready = false;
    _lastInitError = null;
    _preparedAssets = <String>{};
    _preparedWindow = <String>{};
    _windowReady = false;
    try {
      final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      final bundled = manifest.listAssets().toSet();
      for (final key in _requiredAssets) {
        if (!bundled.contains(key)) {
          throw StateError('Required audio asset is missing: $key');
        }
        final expected = _assetHashes[key];
        if (expected == null) {
          throw StateError('Required audio checksum is missing: $key');
        }
        final bytes = await rootBundle.load(key);
        final actual = sha256
            .convert(
              bytes.buffer.asUint8List(
                bytes.offsetInBytes,
                bytes.lengthInBytes,
              ),
            )
            .toString();
        if (actual != expected) {
          throw StateError('Audio checksum does not match: $key');
        }
      }
      // This release has no legacy primer library; an explicit empty request is intentional.
      if (generation != _playGeneration) {
        throw StateError('Audio initialization was stopped.');
      }
      final primer = _primerReady
          ? <String, dynamic>{
              'status': 'ready',
              'assets': <String>[],
              'count': 0,
            }
          : await _channel.invokeMapMethod<String, dynamic>(
              'initializePrimerLibrary',
              <String, dynamic>{
                'assets': <String>[],
                'canonical': <String>[],
                'requested': 0,
              },
            );
      validatePreload(primer, const []);
      if (generation != _playGeneration) {
        throw StateError('Audio initialization was stopped.');
      }
      final electronics = await _channel.invokeMapMethod<String, dynamic>(
        'initializeElectronicsLibrary',
        <String, dynamic>{
          'assets': _requiredAssets,
          'requested': _requiredAssets.length,
          'assetHashes': _assetHashes,
        },
      );
      validatePreload(electronics, _requiredAssets);
      if (generation != _playGeneration) {
        throw StateError('Audio initialization was stopped.');
      }
      _lastInitSnapshot = Map<String, dynamic>.unmodifiable({
        ...?primer,
        'electronics': electronics,
      });
      _preparedAssets = _requiredAssets.toSet();
      _ready = true;
    } catch (error) {
      _lastInitError = error;
      _ready = false;
      rethrow;
    }
  }

  static Future<void> _claimLiveOutput() async {
    LiveTapController.instance.requireLegacyOutput();
    final generation = _playGeneration;
    await LocalPreviewController.instance.takeLiveControl();
    if (generation != _playGeneration) {
      throw StateError('Audio operation was stopped during preview handoff.');
    }
  }

  static Future<void> setPerformanceMix(Map<String, double> levels) async {
    final applied = await _channel.invokeMethod<bool>(
      'setPerformanceMix',
      levels,
    );
    if (applied != true) throw StateError('Phone mix was not applied');
  }

  static Future<void> playPrimerTone(
    String fileName,
    double volume, {
    Duration startDelay = Duration.zero,
    double offsetSeconds = 0,
  }) async {
    await _claimLiveOutput();
    if (!_primerReady ||
        !_preparedPrimers.contains(fileName) ||
        !volume.isFinite) {
      throw StateError(
        'Prepare the validated short primer banks before playback.',
      );
    }
    final generation = _playGeneration;
    final result = await _channel
        .invokeMapMethod<String, dynamic>('playPrimerTone', {
          'fileName': fileName,
          'offsetSeconds': offsetSeconds,
          'volume': volume.clamp(0.0, 1.0),
          'delaySeconds': startDelay.inMicroseconds / 1000000,
        });
    if (generation != _playGeneration ||
        !['immediate', 'scheduled'].contains(result?['mode'])) {
      throw StateError(
        'Primer playback failed or was stopped: ${result?['error'] ?? 'no native success result'}',
      );
    }
  }

  static Future<void> prepareWindow(
    List<String> assets, {
    bool standby = false,
  }) async {
    if (!standby) await _claimLiveOutput();
    final window = assets.toSet().toList();
    if (!_ready ||
        window.length > 5 ||
        window.any((key) => !_preparedAssets.contains(key))) {
      throw StateError('Prepare a verified current/next audio window first.');
    }
    final generation = _playGeneration;
    _windowReady = false;
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'prepareElectronicsWindow',
      {'assets': window, if (standby) 'standby': true},
    );
    if (generation != _playGeneration) {
      throw StateError('Audio preparation was stopped.');
    }
    validatePreload(result, window);
    _preparedWindow = window.toSet();
    _windowReady = true;
  }

  static Future<Map<String, dynamic>?> playElectronicsClip(
    String assetKey,
    double volume, {
    Duration startDelay = Duration.zero,
    double? requestedStartAtMs,
    double offsetSeconds = 0,
    double fadeInSeconds = 0,
  }) async {
    await _claimLiveOutput();
    if (!offsetSeconds.isFinite || offsetSeconds < 0) {
      throw ArgumentError.value(offsetSeconds, "offsetSeconds");
    }
    if (!_ready || !_windowReady || !_preparedWindow.contains(assetKey)) {
      throw StateError('Audio must be prepared before GO: $assetKey');
    }
    // Native playback checks the live route and volume on the same call; avoid
    // a second method-channel round trip on the cue's critical timing path.
    final result = await _channel
        .invokeMapMethod<String, dynamic>('playEventClip', {
          'assetKey': assetKey,
          'offsetSeconds': offsetSeconds,
          'fadeInSeconds': fadeInSeconds.clamp(0.0, 0.2),
          'volume': volume.clamp(0.0, 1.0),
          'startDelayMs': startDelay.inMilliseconds,
          if (requestedStartAtMs != null)
            'requestedStartAtMs': requestedStartAtMs,
        });
    if (result == null ||
        result['status'] == 'failed' ||
        result['mode'] == 'failed' ||
        result['error'] != null) {
      throw StateError('Native audio rejected the prepared cue.');
    }
    return Map<String, dynamic>.unmodifiable(result);
  }

  /// Must bypass preload and cancel native pending starts immediately.
  static Future<void> stopPrimerTone() async {
    _playGeneration++;
    await Future.wait([
      LocalPreviewController.instance.stop(reset: true),
      _channel.invokeMethod<void>('stopPrimerTone'),
    ]);
    LocalPreviewController.instance.releaseLiveControl();
  }

  static Future<Map<String, dynamic>?> outputDiagnostics() async {
    try {
      return await _channel.invokeMapMethod<String, dynamic>(
        'outputDiagnostics',
      );
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> diagnostics() async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'diagnostics',
      );
      final assets = (result?['electronicsWindowAssets'] as List?)
          ?.whereType<String>()
          .toSet();
      _windowReady =
          result?['electronicsWindowStatus'] == 'ready' &&
          result?['electronicsStatus'] == 'ready' &&
          result?['electronicsInitialised'] == true &&
          result?['lastElectronicsError'] == null &&
          assets != null &&
          _preparedWindow.every(assets.contains);
      return result;
    } catch (_) {
      _windowReady = false;
      return null;
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _ready = false;
    _initialization = null;
    _preparationQueue = Future<void>.value();
    _requiredAssets = const [];
    _assetHashes = const {};
    _preparedAssets = <String>{};
    _preparedWindow = <String>{};
    _windowReady = false;
    _lastInitSnapshot = null;
    _lastInitError = null;
    _playGeneration++;
  }
}
