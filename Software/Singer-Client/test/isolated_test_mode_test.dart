import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashlights_client/model/client_state.dart';
import 'package:flashlights_client/network/osc_listener.dart';
import 'package:flashlights_client/network/osc_packet.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'isolated TEST verifies real bank hashes, rejects failures, and STOP cannot be bypassed',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const audio = MethodChannel('ai.keex.flashlights/audioNative');
      const torch = MethodChannel('ai.keex.flashlights/torch');
      var failAudio = false;
      var failBlackout = false;
      var outputVolume = 0.5;
      var audioRoute = 'speaker';
      final played = <String>[];
      messenger.setMockMessageHandler('flutter/assets', (message) async {
        final key = utf8.decode(
          message!.buffer.asUint8List(
            message.offsetInBytes,
            message.lengthInBytes,
          ),
        );
        if (key == 'AssetManifest.bin') {
          return const StandardMessageCodec().encodeMessage(<String, Object>{});
        }
        final file = File(key);
        if (await file.exists()) {
          return ByteData.sublistView(await file.readAsBytes());
        }
        return null;
      });
      messenger.setMockMethodCallHandler(audio, (call) async {
        if (call.method.startsWith('initialize')) {
          final assets = List<String>.from(
            (call.arguments as Map)['assets'] as List,
          );
          return {
            'status': 'ready',
            'assets': assets,
            'count': assets.length,
            'missing': <String>[],
          };
        }
        if (call.method == 'playPrimerTone') {
          played.add((call.arguments as Map)['fileName'] as String);
          return failAudio
              ? {'mode': 'failed', 'error': 'native failure'}
              : {'mode': 'immediate'};
        }
        return <String, Object>{
          'outputReady': audioRoute == 'speaker' && outputVolume > 0,
          'audioRoute': audioRoute,
          'outputVolume': outputVolume,
          'torchAvailable': true,
          'cameraPermission': true,
        };
      });
      messenger.setMockMethodCallHandler(torch, (call) async {
        if (failBlackout && call.arguments == 0.0) {
          throw PlatformException(code: 'TEST_TORCH_FAILURE');
        }
        return null;
      });
      final listener = OscListener.forTesting();
      addTearDown(() {
        listener.disposeForTesting();
        messenger.setMockMessageHandler('flutter/assets', null);
        messenger.setMockMethodCallHandler(audio, null);
        messenger.setMockMethodCallHandler(torch, null);
      });
      client.myIndex.value = 1;
      await listener.dispatchForTesting(
        OSCMessage('/hello', arguments: ['conductor', 2, 'test-session']),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      var sequence = 0;
      Future<void> diagnostic(String action, [String file = '']) =>
          listener.dispatchForTesting(
            OSCMessage(
              '/test/control',
              arguments: [
                1,
                2,
                'test-session',
                ++sequence,
                'test-$sequence',
                DateTime.now().millisecondsSinceEpoch,
                'test-output-1',
                action,
                file,
              ],
            ),
          );
      await diagnostic('primer', 'Short24.mp3');
      expect(
        played,
        isEmpty,
        reason: 'No audition before explicitly entering TEST.',
      );
      audioRoute = 'external';
      await diagnostic('enter');
      expect(client.testMode.value, isFalse);
      expect(
        listener.testAcknowledgements.last[6],
        'failed',
        reason: 'USB/external output must fail before TEST is acknowledged.',
      );
      expect(
        listener.testAcknowledgements.last[8],
        contains('built-in phone speaker'),
      );
      audioRoute = 'speaker';
      outputVolume = 0;
      await diagnostic('enter');
      expect(listener.testAcknowledgements.last[6], 'failed');
      expect(
        listener.testAcknowledgements.last[8],
        contains('raise media volume'),
      );
      outputVolume = 0.5;
      await diagnostic('enter');
      expect(client.testMode.value, isTrue);
      await listener.refreshPreparationDiagnostics(loadPackage: false);
      expect(
        client.testMode.value,
        isTrue,
        reason:
            'Isolated primers do not require a prepared production audio window.',
      );
      await diagnostic('primer', 'Short24_dry.mp3');
      expect(played, ['Short24_dry.mp3']);
      expect(client.audioPlaying.value, isTrue);
      outputVolume = 0;
      await listener.refreshPreparationDiagnostics(loadPackage: false);
      expect(
        client.testMode.value,
        isFalse,
        reason: 'Losing audible output must still cancel isolated TEST.',
      );
      expect(client.audioPlaying.value, isFalse);
      outputVolume = 0.5;
      await diagnostic('enter');
      expect(client.testMode.value, isTrue);
      failAudio = true;
      await diagnostic('primer', 'Short24.mp3');
      expect(listener.testAcknowledgements.last[6], 'failed');
      expect(client.testMode.value, isFalse);
      failBlackout = true;
      await listener.dispatchForTesting(
        OSCMessage(
          '/panic/all-stop',
          arguments: [
            0,
            2,
            'test-session',
            ++sequence,
            'stop-failure',
            DateTime.now().millisecondsSinceEpoch,
          ],
        ),
      );
      expect(
        listener.testAcknowledgements.last[6],
        'failed',
        reason: 'Failed native blackout must not claim stopped output.',
      );
      expect(client.stopped.value, isTrue);
      failBlackout = false;
      await diagnostic('enter');
      expect(listener.testAcknowledgements.last[6], 'rejected');
      expect(client.testMode.value, isFalse);
    },
  );
}
