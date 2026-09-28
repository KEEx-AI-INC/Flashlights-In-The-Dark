import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashlights_client/performer_view.dart';
import 'package:flashlights_client/model/client_state.dart';
import 'package:flashlights_client/model/runtime_package.dart';

void main() {
  testWidgets(
    'simple performer view hides local transport and follows status',
    (tester) async {
      final state = ClientState();
      var stopped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: PerformerView(
            state: state,
            onSetup: () {},
            onReconnect: () {},
            onStop: () async {
              stopped = true;
            },
          ),
        ),
      );
      expect(find.text('Finding the conductor'), findsOneWidget);
      expect(find.text('Play Cue'), findsNothing);
      expect(find.byType(Slider), findsNothing);
      state.connected.value = true;
      state.preparation.value = const PreparationState(status: 'ready');
      await tester.pump();
      expect(find.text('Ready for your cue'), findsOneWidget);
      state.testMode.value = true;
      await tester.pump();
      expect(find.text('Phone check'), findsOneWidget);
      state.stopped.value = true;
      await tester.pump();
      expect(find.text('Stopped safely'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Stop this phone'), 200);
      await tester.ensureVisible(find.text('Stop this phone'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Stop this phone'));
      expect(stopped, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('large text and narrow screen remain scrollable', (tester) async {
    tester.view.resetPhysicalSize();
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        builder:
            (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(2)),
              child: child!,
            ),
        home: PerformerView(
          state: ClientState(),
          onSetup: () {},
          onReconnect: () {},
          onStop: () async {},
        ),
      ),
    );
    await tester.scrollUntilVisible(find.text('Stop this phone'), 200);
    expect(tester.takeException(), isNull);
  });
}
