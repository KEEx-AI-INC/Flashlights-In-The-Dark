import 'package:flutter/material.dart';
import 'live_tap.dart';

/// Dark, nonanimated performance surface; position is supplied by native playback.
class LiveTapMonitorView extends StatelessWidget {
  const LiveTapMonitorView({super.key, required this.controller});
  final LiveTapController controller;
  static const ink = Color(0xFF989898);
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    body: Stack(fit: StackFit.expand, children: [
      const ColoredBox(key: ValueKey('live-tap-dark-overlay'), color: Colors.black),
      SafeArea(child: LayoutBuilder(builder: (context, size) {
        final position = controller.monitorPosition;
        final showPosition = position != null && controller.monitorPositionFresh;
        Widget number(String label, String value, String id) => Expanded(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(label, style: const TextStyle(color: ink, fontSize: 18, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            FittedBox(fit: BoxFit.scaleDown, child: Text(value,
              key: ValueKey('live-tap-$id'), maxLines: 1,
              style: const TextStyle(color: ink, fontSize: 96, height: 1.05,
                fontWeight: FontWeight.w800, fontFeatures: [FontFeature.tabularFigures()]))),
          ]),
        );
        return Center(child: SingleChildScrollView(child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(controller.monitorLabel, key: const ValueKey('live-tap-status'),
                textAlign: TextAlign.center,
                style: const TextStyle(color: ink, fontSize: 22, fontWeight: FontWeight.w600)),
              const SizedBox(height: 32),
              Semantics(label: showPosition ? 'Measure ${position.measure}, beat ${position.beat}' : 'Waiting for score position',
                child: Row(children: [
                  number('MEASURE', showPosition ? '${position.measure}' : '—', 'measure'),
                  const SizedBox(width: 24),
                  number('BEAT', showPosition ? '${position.beat}' : '—', 'beat'),
                ])),
              const SizedBox(height: 32),
              OutlinedButton(key: const ValueKey('live-tap-stop'),
                style: OutlinedButton.styleFrom(foregroundColor: ink,
                  side: const BorderSide(color: Color(0xFF383838)),
                  minimumSize: const Size(180, 48)),
                onPressed: () async { try { await controller.stop('Local monitor STOP'); } catch (_) {} },
                child: const Text('Stop this phone')),
              if (controller.monitorStopped) TextButton(
                style: TextButton.styleFrom(foregroundColor: ink),
                onPressed: controller.dismissMonitor, child: const Text('Back')),
            ])),
        )));
      })),
    ]),
  );
}
