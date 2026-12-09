import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashlights_client/main.dart';

void main() {
  testWidgets('unconnected phone offers reconnect without starting output', (tester) async {
    await tester.pumpWidget(const FlashlightsApp(startNetwork: false));
    await tester.pump();
    expect(find.text('Flashlights in the Dark'), findsOneWidget);
    expect(find.text('Waiting to connect'), findsOneWidget);
    expect(find.byTooltip('Try connection again'), findsOneWidget);
    expect(find.byTooltip('Stop this phone'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('compact phone exposes Fixed Tempo, offline practice and STOP', (tester) async {
    await tester.binding.setSurfaceSize(const Size(375, 667));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const FlashlightsApp(startNetwork: false));
    await tester.pump();
    await tester.tap(find.byTooltip('Performance mode and status'));
    await tester.pumpAndSettle();
    expect(find.text('Fixed Tempo'), findsOneWidget);
    expect(find.textContaining('Practice works without the Mac'), findsOneWidget);
    expect(find.text('Live Tap'), findsNothing);
    expect(find.text('Enter Live Tap'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Stop this phone'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
