import 'dart:convert';

import 'package:flashlights_client/live_tap.dart';
import 'package:flashlights_client/local_preview.dart';
import 'package:flashlights_client/model/client_state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _PracticeAssets extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    final Object value = switch (key) {
      'assets/beat_transport.json' || 'assets/beat_transport_android.json' => {
        'duration': 300,
        'seats': {
          'S1': {'electronics': 'off'},
        },
        'stems': {
          for (final role in ['soprano_l1', 'metronome', 'reference'])
            role: {'file': '$role.wav', 'sha256': 'mock-$role'},
        },
        'attacks': [],
      },
      'assets/primer_banks.json' => {'assets': <String, Object>{}},
      _ => throw StateError('Unexpected practice resource: $key'),
    };
    return ByteData.sublistView(
      Uint8List.fromList(utf8.encode(jsonEncode(value))),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('production iOS refuses experimental output and offers', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final tap = LiveTapController();
    addTearDown(tap.dispose);
    if (experimentalLiveTapEnabled) {
      expect(tap.supported, isTrue);
      return;
    }
    expect(tap.supported, isFalse);
    var stops = 0;
    await expectLater(
      tap.enter(stopExisting: () async => stops++),
      throwsUnsupportedError,
    );
    await expectLater(
      tap.acceptAuthorizedOffer('127.0.0.1', {
        'offerID': 'test',
      }, admissionCurrent: () => true),
      throwsStateError,
    );
    expect(
      stops,
      0,
      reason: 'An experimental offer cannot drain fixed output.',
    );
    expect(tap.ownsOutput, isFalse);
  });

  test(
    'offline saved voice part plays, stops, and replays from zero',
    () async {
      final state =
          ClientState()
            ..singerSeat.value = 'S1'
            ..singerPart.value = 'soprano_l1';
      final preview = LocalPreviewController(
        state: state,
        bundle: _PracticeAssets(),
      );
      addTearDown(preview.dispose);
      const native = MethodChannel('ai.keex.flashlights/audioNative');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final plays = <Map<Object?, Object?>>[];
      var stops = 0;
      messenger.setMockMethodCallHandler(native, (call) async {
        final args = (call.arguments as Map?)?.cast<Object?, Object?>();
        switch (call.method) {
          case 'preview/initializePrimerLibrary':
          case 'preview/initializeElectronicsLibrary':
          case 'preview/prepareElectronicsWindow':
            final assets = args!['assets'] as List;
            return {
              'status': 'ready',
              'assets': assets,
              'count': assets.length,
            };
          case 'preview/setPerformanceMix':
            return true;
          case 'preview/playEventClip':
            plays.add(args!);
            return {'status': 'playing'};
          case 'preview/stopPrimerTone':
            stops++;
            return true;
        }
        throw StateError(
          'Preview accessed non-preview native output: ${call.method}',
        );
      });
      addTearDown(() => messenger.setMockMethodCallHandler(native, null));
      expect(state.connected.value, isFalse);
      await preview.toggle();
      expect(preview.playing, isTrue);
      expect(plays.map((p) => p['assetKey']), [
        'soprano_l1.wav',
        'metronome.wav',
        'reference.wav',
      ]);
      expect(plays.every((p) => p['offsetSeconds'] == 0), isTrue);
      await preview.stop(reset: true);
      expect(preview.playing, isFalse);
      expect(preview.position, 0);
      expect(stops, 1);
      await preview.toggle();
      expect(preview.playing, isTrue);
      expect(plays.skip(3).every((p) => p['offsetSeconds'] == 0), isTrue);
      expect(plays, hasLength(6));
      expect(state.connected.value, isFalse);
      await preview.stop(reset: true);
      expect(stops, 2);
    },
  );
}
