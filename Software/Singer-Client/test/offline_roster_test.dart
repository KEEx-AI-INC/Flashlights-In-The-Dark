import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:flashlights_client/network/osc_listener.dart';
import 'package:flashlights_client/network/osc_packet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flashlights_client/model/client_state.dart';
import 'package:flashlights_client/model/bundled_performer_roster.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'fresh offline launch has the complete official roster without a Mac',
    () async {
      final state = ClientState();
      await state.restorePerformerIdentity(
        await SharedPreferences.getInstance(),
      );
      expect(state.singerRoster.value.length, 59);
      expect(state.singerRoster.value.map((r) => r['id']).toSet().length, 59);
      expect(
        state.singerRoster.value.map((r) => r['choirVoicePart']).toSet(),
        ClientState.officialChoirParts,
      );
      expect(kOfficialChoirRoster.length, 60);
      final operator = kOfficialChoirRoster.singleWhere(
        (row) => (row['part'] ?? '').isEmpty,
      );
      expect(operator['choirVoicePart'], 'Bari/Bass 1');
      expect(operator['part'], isEmpty);
      expect(
        state.singerRoster.value.any((row) => row['id'] == operator['id']),
        isFalse,
      );
      expect(state.singerSeat.value, isEmpty);
      expect(state.claimedSeat.value, isEmpty);
    },
  );

  test(
    'trusted roster metadata is additive, nullable, validated and cached',
    () async {
      final state = ClientState();
      final base = kBundledPerformerRoster.first;
      final controller = {
        'id': base['id'],
        'name': 'Synthetic singer',
        'part': 'tenor_l',
        'choirVoicePart': 'Tenor 2',
      };
      expect(state.applyControllerRoster([controller]), isTrue);
      expect(state.singerRoster.value.first['choirVoicePart'], 'Tenor 2');
      expect(
        state.practicePartForIdentity(state.singerRoster.value.first),
        'tenor_l',
      );
      expect(state.singerRoster.value.length, 59);
      await state.cacheSingerRoster();
      final restarted = ClientState();
      await restarted.restorePerformerIdentity(
        await SharedPreferences.getInstance(),
      );
      expect(restarted.singerRoster.value.first['choirVoicePart'], 'Tenor 2');
      for (final value in [null, 'tenor_l', 42]) {
        expect(
          state.applyControllerRoster([
            {...controller, 'choirVoicePart': value},
          ]),
          isTrue,
        );
        expect(
          state.singerRoster.value.first['choirVoicePart'],
          base['choirVoicePart'],
        );
        expect(state.singerRoster.value.first['part'], 'tenor_l');
      }
      final before = jsonEncode(state.singerRoster.value);
      expect(state.applyControllerRoster([controller, controller]), isFalse);
      expect(
        state.applyControllerRoster([
          {'id': 'broken', 'part': null},
        ]),
        isFalse,
      );
      expect(jsonEncode(state.singerRoster.value), before);
    },
  );

  test(
    'saved manual practice choices survive controller updates and offline restart',
    () async {
      final state = ClientState();
      final first = kBundledPerformerRoster[0];
      final second = kBundledPerformerRoster[1];
      state.singerSeat.value = first['id']!;
      state.singerName.value = 'Saved custom name';
      state.singerPart.value = 'alto_shadow';
      await state.savePerformerIdentity();
      state.singerSeat.value = second['id']!;
      state.singerName.value = second['name']!;
      state.singerPart.value = 'soprano_l2';
      await state.savePerformerIdentity();
      state.applyControllerRoster([
        {...first, 'part': 'tenor_l', 'choirVoicePart': 'Tenor 1'},
      ]);
      await state.cacheSingerRoster();
      expect(
        state.practicePartForIdentity(state.singerRoster.value.first),
        'alto_shadow',
      );
      expect(state.singerPart.value, 'soprano_l2');
      expect(state.claimedSeat.value, isEmpty);
      final restarted = ClientState();
      await restarted.restorePerformerIdentity(
        await SharedPreferences.getInstance(),
      );
      expect(restarted.singerPart.value, 'soprano_l2');
      expect(
        restarted.practicePartForIdentity(restarted.singerRoster.value.first),
        'alto_shadow',
      );
      expect(restarted.practicePartForIdentity(second), 'soprano_l2');
    },
  );

  test(
    'empty/invalid old roster caches never remove offline defaults or saved identity',
    () async {
      for (final cached in ['[]', '{broken', '[{"id":null}]']) {
        SharedPreferences.setMockInitialValues({
          'controllerSingerRoster': cached,
          'performerIdentitySeat': 'legacy-seat',
          'performerIdentityName': 'Existing singer',
          'performerIdentityPart': 'bass_l',
          'performerPracticeParts': '{broken',
        });
        final state = ClientState();
        await state.restorePerformerIdentity(
          await SharedPreferences.getInstance(),
        );
        expect(state.singerRoster.value.length, 59);
        expect(state.singerName.value, 'Existing singer');
        expect(state.singerPart.value, 'bass_l');
      }
    },
  );
  testWidgets('roster metadata accepts only the paired session and sender', (
    tester,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const audio = MethodChannel('ai.keex.flashlights/audioNative');
    const torch = MethodChannel('ai.keex.flashlights/torch');
    messenger.setMockMethodCallHandler(audio, (_) async => null);
    messenger.setMockMethodCallHandler(torch, (_) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(audio, null);
      messenger.setMockMethodCallHandler(torch, null);
      client.resetBundledPerformerRoster();
    });
    final listener = OscListener.forTesting();
    addTearDown(listener.disposeForTesting);
    client.resetBundledPerformerRoster();
    final base = kBundledPerformerRoster.first;
    final payload = jsonEncode([
      {
        'id': base['id'],
        'name': 'Synthetic paired singer',
        'part': 'tenor_l',
        'choirVoicePart': 'Tenor 2',
      },
    ]);
    await listener.dispatchForTesting(
      OSCMessage('/hello', arguments: ['conductor', 2, 'roster-session']),
    );
    await listener.dispatchForTesting(
      OSCMessage('/roster/list', arguments: ['old-session', payload]),
    );
    expect(
      client.singerRoster.value.first['choirVoicePart'],
      base['choirVoicePart'],
    );
    await listener.dispatchForTesting(
      OSCMessage('/roster/list', arguments: ['roster-session', payload]),
      sender: '192.0.2.123',
    );
    expect(
      client.singerRoster.value.first['choirVoicePart'],
      base['choirVoicePart'],
    );
    await listener.dispatchForTesting(
      OSCMessage('/roster/list', arguments: ['roster-session', payload]),
    );
    expect(client.singerRoster.value.first['choirVoicePart'], 'Tenor 2');
    await listener.dispatchForTesting(
      OSCMessage('/hello', arguments: ['conductor', 2, 'new-session']),
    );
    expect(client.singerRoster.value.first['choirVoicePart'], 'Tenor 2');
    expect(client.singerRoster.value.length, 59);
    listener.disposeForTesting();
    await tester.pump();
  });
}
