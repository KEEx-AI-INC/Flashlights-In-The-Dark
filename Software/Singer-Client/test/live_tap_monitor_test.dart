import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flashlights_client/live_tap.dart';
import 'package:flashlights_client/live_tap_monitor_view.dart';
import 'package:flashlights_client/live_tap_score_position.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final map=LiveTapScoreMap.fromJson(jsonDecode(File('assets/live_tap_score_positions.json').readAsStringSync()) as Map<String,dynamic>);
  test('authored meter and beat boundaries, lead-in and tail', () {
    expect(map.at(map.beats.first.seconds-0.001), isNull);
    for (var i=0;i<map.beats.length;i++) {
      final beat=map.beats[i];
      expect(map.at(beat.seconds),same(beat));
      if(i>0) expect(map.at(beat.seconds-0.0001),same(map.beats[i-1]));
    }
    expect(map.at(441.844458)?.measure,141);
    expect(map.at(double.nan),isNull);
  });
  testWidgets('dark monitor renders large bold position in portrait and landscape', (tester) async {
    final font=FontLoader('SystemTest')..addFont(Future.value(ByteData.sublistView(File('/System/Library/Fonts/SFNS.ttf').readAsBytesSync())));
    await font.load();
    final c=LiveTapController(supported:true);
    c.monitorVisible=true;c.monitorLabel='Following the conductor';
    c.monitorPosition=map.at(100);c.monitorPositionFresh=true;
    addTearDown(c.dispose);
    for(final size in [const Size(390,844),const Size(844,390)]) {
      tester.view.physicalSize=size;tester.view.devicePixelRatio=1;
      await tester.pumpWidget(RepaintBoundary(key:const ValueKey('image'),child:MaterialApp(
        debugShowCheckedModeBanner:false,theme:ThemeData(brightness:Brightness.dark,fontFamily:'SystemTest'),home:LiveTapMonitorView(controller:c))));
      expect(find.byKey(const ValueKey('live-tap-dark-overlay')),findsOneWidget);
      final text=tester.widget<Text>(find.byKey(const ValueKey('live-tap-measure')));
      expect(text.style?.fontWeight,FontWeight.w800);expect(text.style?.fontSize,96);
      expect(find.text('${c.monitorPosition!.measure}'),findsOneWidget);
      expect(tester.takeException(),isNull);
      await expectLater(find.byKey(const ValueKey('image')),matchesGoldenFile('goldens/live-tap-${size.width.toInt()}.png'));
    }
    tester.view.resetPhysicalSize();tester.view.resetDevicePixelRatio();
  });
  test('monitor accepts current native progression, rejects stale and post-stop events', () async {
    const channel=MethodChannel('test/live-tap-monitor');
    final messenger=TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // This experimental test uses the original source fixture; the concert
    // pubspec deliberately does not bundle it.
    messenger.setMockMessageHandler('flutter/assets', (request) async {
      if (const StringCodec().decodeMessage(request) != 'assets/live_tap_score_positions.json') return null;
      return ByteData.sublistView(File('assets/live_tap_score_positions.json').readAsBytesSync());
    });
    addTearDown(() {
      messenger.setMockMessageHandler('flutter/assets', null);
      rootBundle.evict('assets/live_tap_score_positions.json');
    });
    var generation=0;
    messenger.setMockMethodCallHandler(channel,(call) async {
      if(call.method=='offer') generation=(call.arguments as Map)['generation'] as int;
      return null;
    });
    final c=LiveTapController(channel:channel,supported:true);
    c.registerLocalEntry(() => c.enter(stopExisting:() async {}));
    await c.bootstrapCompleted();
    await c.acceptAuthorizedOffer('127.0.0.1',{'sessionID':'session','offerID':'offer'},admissionCurrent:()=>true);
    var sequence=0;
    Future<void> event(String phase,{double? source,int? seq}) async {
      final data=const StandardMethodCodec().encodeMethodCall(MethodCall('monitor',{
        'generation':generation,'sequence':seq ?? ++sequence,'session':'session','offer':'offer',
        'run':'run','epoch':1,'phase':phase,
        if(source!=null) 'sourceSeconds':source, if(source!=null) 'sampleAgeSeconds':0.01,
      }));
      await messenger.handlePlatformMessage(channel.name,data,(_){ });
    }
    await event('connected');expect(c.monitorVisible,true);
    await event('preparing');await event('ready');await event('scheduled');
    await event('playing',source:map.beats[0].seconds);expect(c.monitorPosition?.measure,1);
    await event('playing',source:100);final expected=map.at(100)!;
    expect(c.monitorPosition?.measure,expected.measure);expect(c.monitorPosition?.beat,expected.beat);
    await event('playing',source:20,seq:1);expect(c.monitorPosition?.measure,expected.measure);
    await event('tail',source:430);expect(c.monitorPosition?.measure,141);
    await event('completed');expect(c.monitorCompleted,true);expect(c.monitorStopped,true);
    await event('playing',source:20);expect(c.monitorLabel,'Performance complete');
    c.dispose();messenger.setMockMethodCallHandler(channel,null);
  });
}
