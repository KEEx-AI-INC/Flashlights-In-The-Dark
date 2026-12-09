import 'package:flutter_test/flutter_test.dart';
import 'package:flashlights_client/model/client_state.dart';
import 'package:flashlights_client/model/bundled_performer_roster.dart';

void main() {
  test('distributed client starts without private singer identities or routing claims', () {
    expect(kBundledPerformerRoster, isEmpty);
    final state = ClientState();
    expect(state.singerRoster.value, isEmpty);
    expect(state.singerSeat.value, isEmpty);
    expect(state.claimedSeat.value, isEmpty);
  });
}
