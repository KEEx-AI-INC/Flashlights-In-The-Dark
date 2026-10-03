import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flashlights_client/model/client_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'controller roster and singer choice survive a restart without changing routing',
    () async {
      SharedPreferences.setMockInitialValues({});
      final first = ClientState();
      expect(first.singerRoster.value.length, 59);
      first.applyControllerRoster([
        {'id': 'r1c1', 'name': 'Test Singer', 'part': 'alto_shadow'},
      ]);
      await first.cacheSingerRoster();
      first.singerSeat.value = 'r1c1';
      first.singerName.value = 'Test Singer';
      first.singerPart.value = 'alto_shadow';
      await first.savePerformerIdentity();
      final restored = ClientState();
      final slot = restored.myIndex.value;
      await restored.restorePerformerIdentity(
        await SharedPreferences.getInstance(),
      );
      expect(restored.singerRoster.value.length, 59);
      expect(
        restored.singerRoster.value.singleWhere(
          (row) => row['id'] == 'r1c1',
        )['name'],
        'Test Singer',
      );
      expect(restored.singerSeat.value, 'r1c1');
      expect(restored.singerName.value, 'Test Singer');
      expect(restored.myIndex.value, slot);
      restored.applyControllerRoster([]);
      await restored.cacheSingerRoster();
      final empty = ClientState();
      await empty.restorePerformerIdentity(
        await SharedPreferences.getInstance(),
      );
      expect(empty.singerRoster.value.length, 59);
      expect(empty.singerName.value, 'Test Singer');
    },
  );
}
