// This is a basic Flutter widget test.
//
// To perform an interaction with a widget in your test, use the WidgetTester
// utility in the flutter_test package. For example, you can send tap and scroll
// gestures. You can also use WidgetTester to find child widgets in the widget
// tree, read text, and verify that the values of widget properties are correct.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flashlights_client/main.dart';

void main() {
  testWidgets('Bootstrap screen shows header and refresh button', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(const FlashlightsApp(startNetwork: false));
    await tester.pump();

    expect(find.text('Flashlights'), findsOneWidget);
    expect(find.text('Finding the conductor'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Try connection again'), 200);
    expect(find.text('Try connection again'), findsOneWidget);
  });

  testWidgets('phone readiness and test controls fit a compact phone', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(375, 667));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const FlashlightsApp(startNetwork: false));
    await tester.pump();
    await tester.tap(find.byTooltip('Help & setup'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Connection & phone checks'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const Key('phoneReadinessButton')), findsOneWidget);
    await tester.tap(find.byKey(const Key('phoneReadinessButton')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Phone checks'), findsOneWidget);
    expect(find.text('Test light'), findsOneWidget);
    expect(find.text('Test speaker'), findsOneWidget);
    expect(find.text('Stop tests'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Done'));
    await tester.pump(const Duration(milliseconds: 300));
  });
}
