import 'dart:convert';
import 'dart:io';
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashlights_client/model/client_state.dart';
import 'package:flashlights_client/model/event_recipe.dart';
import 'package:flashlights_client/model/runtime_package.dart';
import 'package:flashlights_client/native_audio.dart';
import 'package:flashlights_client/network/cue_scheduler.dart';
import 'package:flashlights_client/network/osc_listener.dart';
import 'package:flashlights_client/network/osc_packet.dart';

RuntimePackage fixturePackage({
  bool ready = true,
  List<String> assets = const [],
}) {
  final json = <String, dynamic>{
    'releaseCapability': kReleaseCapability,
    'profileId': 'v36_rehearsal',
    'runtimeReady': ready,
    'requiredAudioAssets': assets,
    'audioAssetHashes': <String, String>{},
    'endpoints': <dynamic>[],
  };
  json['showHash'] = runtimePackageHash(json);
  return RuntimePackage.fromJson(json);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'link loss cancels pending work but preserves an explicit STOP across repeated reconnects',
    (tester) async {
      var plays = 0;
      final scheduler = CueScheduler()..enterSession('show');
      for (var loss = 0; loss < 20; loss++) {
        scheduler.schedule(const Duration(milliseconds: 100), () => plays++);
        scheduler
            .cancel(); // conductor-link loss: local cancellation, no operator STOP
        scheduler.enterSession('show');
        expect(scheduler.stopped, isFalse);
      }
      await tester.pump(const Duration(seconds: 1));
      expect(plays, 0);
      scheduler.cancel(latch: true);
      for (var reconnect = 0; reconnect < 20; reconnect++) {
        scheduler.cancel();
        scheduler.enterSession('show');
        expect(scheduler.schedule(Duration.zero, () => plays++), isFalse);
      }
      await tester.pump();
      expect(plays, 0);
      expect(scheduler.stopped, isTrue);
    },
  );
  test(
    'STOP interrupts pending initialization without waiting for it',
    () async {
      const native = MethodChannel('ai.keex.flashlights/audioNative');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler(
        'flutter/assets',
        (_) async =>
            const StandardMessageCodec().encodeMessage(<String, Object>{}),
      );
      final primer = Completer<Map<String, Object>>();
      final entered = Completer<void>();
      final calls = <String>[];
      messenger.setMockMethodCallHandler(native, (call) async {
        calls.add(call.method);
        if (call.method == 'initializePrimerLibrary') {
          entered.complete();
          return primer.future;
        }
        return null;
      });
      try {
        final initialization = NativeAudio.ensureInitialized();
        final rejected = expectLater(initialization, throwsStateError);
        await entered.future;
        await NativeAudio.stopPrimerTone();
        expect(calls, ['initializePrimerLibrary', 'stopPrimerTone']);
        expect(NativeAudio.isReady, isFalse);
        primer.complete({
          'status': 'ready',
          'assets': <String>[],
          'count': 0,
          'missing': <String>[],
        });
        await rejected;
        expect(NativeAudio.isReady, isFalse);
        expect(calls, isNot(contains('initializeElectronicsLibrary')));
      } finally {
        messenger.setMockMessageHandler('flutter/assets', null);
        messenger.setMockMethodCallHandler(native, null);
      }
    },
  );
  test(
    'failed native initialization never reports ready and has no implicit retry',
    () async {
      const native = MethodChannel('ai.keex.flashlights/audioNative');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler(
        'flutter/assets',
        (_) async =>
            const StandardMessageCodec().encodeMessage(<String, Object>{}),
      );
      final calls = <String>[];
      messenger.setMockMethodCallHandler(native, (call) async {
        calls.add(call.method);
        return {
          'status':
              call.method == 'initializePrimerLibrary' ? 'ready' : 'partial',
          'assets': <String>[],
          'count': 0,
          'missing': <String>[],
        };
      });
      try {
        await expectLater(
          NativeAudio.ensureInitialized(),
          throwsA(isA<PlatformException>()),
        );
        expect(NativeAudio.isReady, isFalse);
        expect(NativeAudio.lastInitError, isNotNull);
        expect(calls, [
          'initializePrimerLibrary',
          'initializeElectronicsLibrary',
        ]);
      } finally {
        messenger.setMockMessageHandler('flutter/assets', null);
        messenger.setMockMethodCallHandler(native, null);
      }
    },
  );

  test('native pending window cannot become ready after STOP', () async {
    const native = MethodChannel('ai.keex.flashlights/audioNative');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler(
      'flutter/assets',
      (_) async =>
          const StandardMessageCodec().encodeMessage(<String, Object>{}),
    );
    final window = Completer<Map<String, Object>>();
    var stops = 0;
    final ready = <String, Object>{
      'status': 'ready',
      'assets': <String>[],
      'count': 0,
      'missing': <String>[],
    };
    messenger.setMockMethodCallHandler(native, (call) async {
      if (call.method == 'prepareElectronicsWindow') return window.future;
      if (call.method == 'stopPrimerTone') {
        stops++;
        return null;
      }
      return ready;
    });
    try {
      await NativeAudio.prepareAssets([], {});
      final preparation = NativeAudio.prepareWindow([]);
      final rejected = expectLater(preparation, throwsStateError);
      await NativeAudio.stopPrimerTone();
      expect(stops, 1);
      window.complete(ready);
      await rejected;
    } finally {
      messenger.setMockMessageHandler('flutter/assets', null);
      messenger.setMockMethodCallHandler(native, null);
    }
  });
  tearDown(() {
    client.runtimePackage.value = null;
    client.eventRecipes.value = [];
    client.preparation.value = const PreparationState();
    client.stopped.value = false;
    client.clockOffsetMs.value = 0;
    client.connected.value = false;
    NativeAudio.resetForTesting();
  });

  test('generated Python package verifies using the exact canonical bytes', () {
    final source = File('assets/event_recipes.json').readAsStringSync();
    final decoded = jsonDecode(source) as Map<String, dynamic>;
    final package = RuntimePackage.fromJson(decoded, source: source);
    expect(package.showHash, decoded['showHash']);
    final events = EventRecipeBundle.fromJson(decoded).events;
    expect(events, hasLength(23));
    final state = ClientState()..runtimePackage.value = package;
    final endpoints = (decoded['endpoints'] as List).cast<Map>();
    expect(endpoints, hasLength(36));
    for (final event in events) {
      for (final endpoint in endpoints) {
        final slot = endpoint['slot'] as int;
        expect(
          state.lightingForSlot(event, slot),
          same(event.lighting!.parts['slot_$slot']),
        );
        expect(
          state.electronicsForSlot(event, slot),
          same(event.electronicsByPart['slot_$slot']),
        );
        if (endpoint['role'] == 'reserve') {
          expect(state.electronicsForSlot(event, slot), isNull);
          expect(
            state
                .lightingForSlot(event, slot)!
                .keyframes
                .every((frame) => frame.level == 0),
            isTrue,
          );
          expect(state.seatForSlot(slot)!.label, contains('Reserve'));
        } else {
          expect(state.partForSlot(slot)!.recipeKey, endpoint['audioLane']);
        }
      }
    }
  });

  test('tampered source and duplicate show hash are rejected', () {
    final source = File('assets/event_recipes.json').readAsStringSync();
    final decoded = jsonDecode(source) as Map<String, dynamic>;
    final tampered = source.replaceFirst('v36_rehearsal', 'v36_tampered');
    expect(
      () => RuntimePackage.fromJson(
        jsonDecode(tampered) as Map<String, dynamic>,
        source: tampered,
      ),
      throwsFormatException,
    );
    final duplicate = source.trimRight().replaceFirst(
      RegExp(r'}$'),
      ',"showHash":"${decoded['showHash']}"}',
    );
    expect(
      () => RuntimePackage.fromJson(
        jsonDecode(duplicate) as Map<String, dynamic>,
        source: duplicate,
      ),
      throwsFormatException,
    );
  });

  test('a runtime-ready package cannot omit required audio checksums', () {
    expect(
      () => fixturePackage(assets: ['missing.mp3']),
      throwsFormatException,
    );
    expect(
      fixturePackage(ready: false, assets: ['missing.mp3']).runtimeReady,
      isFalse,
    );
  });

  test('native preload only succeeds for exact verified asset replies', () {
    NativeAudio.validatePreload(
      {
        'status': 'ready',
        'count': 1,
        'assets': ['a'],
        'missing': [],
      },
      ['a'],
    );
    NativeAudio.validatePreload({
      'status': 'ready',
      'count': 0,
      'assets': [],
      'missing': [],
    }, []);
    for (final reply in <Map<String, dynamic>?>[
      null,
      {'status': 'ready', 'count': 1},
      {
        'status': 'partial',
        'count': 1,
        'assets': ['a'],
      },
      {
        'status': 'ready',
        'count': 1,
        'assets': ['wrong'],
      },
      {
        'status': 'ready',
        'count': 1,
        'assets': ['a'],
        'missing': ['b'],
      },
    ]) {
      expect(
        () => NativeAudio.validatePreload(reply, ['a']),
        throwsA(isA<PlatformException>()),
      );
    }
  });

  test(
    'STOP invokes native stop without initialization or asset loading',
    () async {
      final calls = <String>[];
      const channel = MethodChannel('ai.keex.flashlights/audioNative');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            return null;
          });
      await NativeAudio.stopPrimerTone();
      expect(calls, ['stopPrimerTone']);
      expect(NativeAudio.isReady, isFalse);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    },
  );

  test(
    'an unprepared audio cue fails immediately and never starts preload',
    () async {
      await expectLater(
        NativeAudio.playElectronicsClip('missing.mp3', 1),
        throwsStateError,
      );
      expect(NativeAudio.isReady, isFalse);
    },
  );

  testWidgets(
    'pending GO is cancelled by stop and same session cannot unlatch panic',
    (tester) async {
      var micros = 0;
      var plays = 0;
      final scheduler = CueScheduler(monotonicMicroseconds: () => micros)
        ..enterSession('one');
      scheduler.schedule(const Duration(milliseconds: 100), () => plays++);
      scheduler.cancel(latch: true);
      scheduler.enterSession('one');
      expect(scheduler.stopped, isTrue);
      expect(scheduler.schedule(Duration.zero, () => plays++), isFalse);
      micros = 200000;
      await tester.pump(const Duration(milliseconds: 200));
      expect(plays, 0);
      scheduler.enterSession('two');
      scheduler.schedule(Duration.zero, () => plays++);
      await tester.pump(const Duration(milliseconds: 1));
      expect(plays, 1);
      scheduler.cancel();
    },
  );

  testWidgets('suspended timer cannot replay an overdue start', (tester) async {
    var micros = 0;
    var plays = 0;
    final scheduler = CueScheduler(monotonicMicroseconds: () => micros)
      ..enterSession('one');
    scheduler.schedule(const Duration(milliseconds: 100), () => plays++);
    micros = 1000000;
    await tester.pump(const Duration(milliseconds: 100));
    expect(plays, 0);
    expect(scheduler.pendingCount, 0);
  });

  test(
    'clock sign is conductor minus client for positive and negative skew',
    () {
      final local = DateTime.fromMillisecondsSinceEpoch(10000);
      client.clockOffsetMs.value = 700;
      expect(
        playbackDelayForStartAtMs(11000, now: local),
        const Duration(milliseconds: 300),
      );
      client.clockOffsetMs.value = -700;
      expect(
        playbackDelayForStartAtMs(9600, now: local),
        const Duration(milliseconds: 300),
      );
      expect(cueTimestampIsFresh(9300, startAtMs: 9000, now: local), isFalse);
      expect(cueTimestampIsFresh(9300, startAtMs: 9600, now: local), isTrue);
      expect(cueTimestampIsFresh(double.nan, now: local), isFalse);
    },
  );

  testWidgets(
    'duplicate GO is acknowledged once more but never rescheduled; panic cancels it',
    (tester) async {
      final torchLevels = <num>[];
      const torch = MethodChannel('ai.keex.flashlights/torch');
      const audio = MethodChannel('ai.keex.flashlights/audioNative');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(torch, (call) async {
        torchLevels.add(call.arguments as num);
        return null;
      });
      messenger.setMockMethodCallHandler(audio, (call) async => null);
      final listener = OscListener.forTesting();
      addTearDown(() {
        listener.disposeForTesting();
        messenger.setMockMethodCallHandler(torch, null);
        messenger.setMockMethodCallHandler(audio, null);
      });
      await listener.dispatchForTesting(
        OSCMessage('/hello', arguments: ['conductor', 2, 'one']),
      );
      await tester.pump();
      final package = fixturePackage();
      client.runtimePackage.value = package;
      client.myIndex.value = 1;
      client.eventRecipes.value = [
        EventRecipe(
          id: 1,
          measure: null,
          measureToken: null,
          scoreMeasureOrdinal: null,
          position: null,
          scoreLabel: null,
          primerAssignments: {},
          electronicsAssignments: {},
          electronicsByPart: {},
          lighting: EventLighting(
            summary: 'test',
            scoreDynamics: 'test',
            designTags: [],
            durationMs: 1000,
            parts: {
              'slot_1': LightingAssignment(
                label: 'test',
                summary: 'test',
                motion: 'hold',
                peakLevel: 1,
                durationMs: 1000,
                keyframes: [
                  LightingKeyframe(atMs: 0, level: 1),
                  LightingKeyframe(atMs: 1000, level: 0),
                ],
              ),
            },
          ),
        ),
      ];
      client.preparation.value = PreparationState(
        status: 'ready',
        showHash: package.showHash,
        eventId: 1,
      );
      final now = DateTime.now().millisecondsSinceEpoch;
      final go = OSCMessage(
        '/event/trigger',
        arguments: [
          1,
          2,
          'one',
          10,
          'go',
          now,
          1,
          now + 500,
          'lighting_only',
          kReleaseCapability,
          package.showHash,
          0,
          0.5,
        ],
      );
      await listener.dispatchForTesting(go);
      expect(listener.networkDiagnosticsSnapshot()['pendingStarts'], 1);
      await listener.dispatchForTesting(go);
      expect(listener.networkDiagnosticsSnapshot()['pendingStarts'], 1);
      expect(
        listener.testAcknowledgements.where((args) => args[2] == 'go'),
        hasLength(2),
      );
      final staleArgs =
          List<Object>.from(go.arguments)
            ..[3] = 9
            ..[4] = 'rejected-old-go';
      final staleGo = OSCMessage('/event/trigger', arguments: staleArgs);
      await listener.dispatchForTesting(staleGo);
      await listener.dispatchForTesting(staleGo);
      expect(
        listener.testAcknowledgements
            .where((args) => args[2] == 'rejected-old-go')
            .map((args) => args[6]),
        ['rejected', 'rejected'],
      );
      // A panic with a lower sequence still stops outputs; it is not ordinary cue ordering.
      await listener.dispatchForTesting(
        OSCMessage(
          '/panic/all-stop',
          arguments: [0, 2, 'one', 9, 'panic', now],
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(torchLevels.where((level) => level > 0), isEmpty);
      expect(listener.networkDiagnosticsSnapshot()['pendingStarts'], 0);
      expect(client.stopped.value, isTrue);
      await listener.dispatchForTesting(
        OSCMessage('/hello', arguments: ['conductor', 2, 'one']),
      );
      expect(client.stopped.value, isTrue);
      await listener.dispatchForTesting(
        OSCMessage('/hello', arguments: ['conductor', 2, 'two']),
      );
      await tester.pump();
      expect(client.stopped.value, isFalse);
      expect(client.preparation.value.status, 'preparing');
      await listener.dispatchForTesting(
        OSCMessage(
          '/panic/all-stop',
          arguments: [0, 2, 'two', 1, 'second-panic', now],
        ),
      );
      await listener.dispatchForTesting(
        OSCMessage('/hello', arguments: ['conductor', 2, 'one']),
      );
      expect(client.stopped.value, isTrue);
      expect(listener.networkDiagnosticsSnapshot()['showSessionId'], 'two');
      await listener.dispatchForTesting(
        OSCMessage('/hello', arguments: ['conductor', 2, 'three']),
      );
      await tester.pump();
      client.preparation.value = PreparationState(
        status: 'ready',
        showHash: package.showHash,
        eventId: 1,
      );
      messenger.setMockMethodCallHandler(torch, (call) async {
        if ((call.arguments as num) > 0) {
          throw PlatformException(code: 'TORCH_ERROR');
        }
        return null;
      });
      await listener.dispatchForTesting(
        OSCMessage(
          '/flash/on',
          arguments: [
            1,
            2,
            'three',
            1,
            'torch-failure',
            DateTime.now().millisecondsSinceEpoch,
            1.0,
          ],
        ),
      );
      expect(client.preparation.value.status, 'failed');
      expect(
        listener.testAcknowledgements
            .where((args) => args[2] == 'torch-failure')
            .map((args) => args[6]),
        ['failed'],
      );
      await tester.pump();
      listener.disposeForTesting();
    },
  );
}
