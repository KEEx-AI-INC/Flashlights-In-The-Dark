import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'model/client_state.dart';
import 'model/performance_monitor.dart';

/// Static dark surfaces: no blur, animated transitions or brightness changes.
class PerformanceMonitorView extends StatelessWidget {
  const PerformanceMonitorView({
    super.key,
    required this.state,
    required this.child,
    required this.onStop,
    required this.onReconnect,
  });
  final ClientState state;
  final Widget child;
  final Future<void> Function() onStop;
  final VoidCallback onReconnect;
  static const _primary = Color(0xFF989898);
  static const _secondary = Color(0xFF888888);

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder:
        (context, space) => AnimatedBuilder(
          animation: Listenable.merge([
            state.performanceMonitor,
            state.connected,
            state.flashOn,
            state.audioPlaying,
          ]),
          child: child,
          builder: (context, background) {
            final monitor = state.performanceMonitor;
            final landscape = space.maxWidth > space.maxHeight;
            final scale = MediaQuery.textScalerOf(context).scale(1);
            final availableHeight =
                space.maxHeight - MediaQuery.paddingOf(context).vertical;
            final width =
                landscape
                    ? math.min(space.maxWidth - 16, 720.0)
                    : math.min(
                      space.maxWidth - 24,
                      math.max(
                        space.maxWidth * .60,
                        280 * scale.clamp(1.0, 1.35),
                      ),
                    );
            final height = math.min(
              availableHeight - 16,
              landscape || availableHeight < 650 || scale > 1.15
                  ? availableHeight - 16
                  : space.maxHeight * .80,
            );
            final title = switch (monitor.phase) {
              PhonePerformancePhase.idle => 'Standing by',
              PhonePerformancePhase.preparing => 'Preparing phone',
              PhonePerformancePhase.ready => 'Phone prepared',
              PhonePerformancePhase.scheduled =>
                monitor.remainingSeconds > 0
                    ? 'Starting in ${monitor.remainingSeconds}s'
                    : 'Start cue due',
              PhonePerformancePhase.performing => 'Following cues',
              PhonePerformancePhase.stopping => 'Stopping phone',
              PhonePerformancePhase.stopped => 'Phone stopped',
              PhonePerformancePhase.cancelled => 'Cancelled',
              PhonePerformancePhase.held => 'Phone on hold',
              PhonePerformancePhase.error => 'Check this phone',
            };
            Widget fitted(String value, double size, {Key? key}) => FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                value,
                key: key,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: size,
                  color: _primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            );
            Widget badge(String id, String label, String value) => Container(
              key: ValueKey('monitor-badge-$id'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFF0C0C0C),
                border: Border.all(color: const Color(0xFF252525)),
                borderRadius: BorderRadius.circular(6),
              ),
              child:
                  landscape
                      ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Expanded(child: fitted(label, 14)),
                          Expanded(child: fitted(value, 18)),
                        ],
                      )
                      : Row(
                        children: [
                          Expanded(child: fitted(label, 16)),
                          Expanded(
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: fitted(value, 18),
                            ),
                          ),
                        ],
                      ),
            );
            final badges = [
              badge(
                'link',
                'Mac link',
                state.connected.value ? 'Connected' : 'Reconnecting',
              ),
              badge(
                'audio',
                'Audio cues',
                state.audioPlaying.value ? 'Active' : 'Inactive',
              ),
              badge(
                'light',
                'Light command',
                state.flashOn.value ? 'On' : 'Off',
              ),
            ];
            final buttonStyle = OutlinedButton.styleFrom(
              foregroundColor: _primary,
              disabledForegroundColor: const Color(0xFF666666),
              side: const BorderSide(color: Color(0xFF444444)),
              backgroundColor: const Color(0xFF080808),
              overlayColor: const Color(0xFF222222),
              animationDuration: Duration.zero,
              textStyle: Theme.of(
                context,
              ).textTheme.labelLarge!.copyWith(fontSize: 16),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 48),
            );
            final stop = OutlinedButton.icon(
              key: const ValueKey('monitor-stop'),
              style: buttonStyle,
              onPressed: () async {
                await onStop();
              },
              icon: const Icon(Icons.stop_circle_outlined, size: 20),
              label: const Text('Stop this phone', maxLines: 1),
            );
            final reconnect = OutlinedButton(
              key: const ValueKey('monitor-reconnect'),
              style: buttonStyle,
              onPressed: state.connected.value ? null : onReconnect,
              child: const Text('Reconnect', maxLines: 1),
            );
            final back = OutlinedButton(
              key: const ValueKey('monitor-back'),
              style: buttonStyle,
              onPressed: monitor.canDismiss ? monitor.dismiss : null,
              child: const Text('Back', maxLines: 1),
            );
            return Stack(
              fit: StackFit.expand,
              children: [
                ExcludeFocus(
                  excluding: monitor.visible,
                  child: ExcludeSemantics(
                    excluding: monitor.visible,
                    child: AbsorbPointer(
                      absorbing: monitor.visible,
                      child: background,
                    ),
                  ),
                ),
                if (monitor.visible) ...[
                  const Positioned.fill(
                    child: ColoredBox(color: Color(0xF5000000)),
                  ),
                  SafeArea(
                    child: Center(
                      child: SizedBox(
                        key: const ValueKey('performance-monitor-card'),
                        width: width,
                        height: height,
                        child: TickerMode(
                          enabled: false,
                          child: Material(
                            color: const Color(0xFF080808),
                            borderRadius: BorderRadius.circular(16),
                            child: Padding(
                              padding: EdgeInsets.all(landscape ? 8 : 16),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(
                                    height: 22 * scale,
                                    child: fitted(
                                      'PERFORMANCE · THIS PHONE',
                                      14,
                                    ),
                                  ),
                                  SizedBox(
                                    key: const ValueKey('monitor-heading-slot'),
                                    height: 48 * scale,
                                    child: Semantics(
                                      liveRegion: true,
                                      child: fitted(
                                        title,
                                        34,
                                        key: const ValueKey(
                                          'performance-monitor-title',
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Expanded(
                                    child: SizedBox(
                                      key: const ValueKey(
                                        'monitor-detail-slot',
                                      ),
                                      child: SingleChildScrollView(
                                        child: Text(
                                          monitor.detail,
                                          style: const TextStyle(
                                            color: _secondary,
                                            fontSize: 20,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  SizedBox(
                                    height: (landscape ? 54 : 120) * scale,
                                    child:
                                        landscape
                                            ? Row(
                                              children: [
                                                for (
                                                  var i = 0;
                                                  i < badges.length;
                                                  i++
                                                ) ...[
                                                  if (i > 0)
                                                    const SizedBox(width: 6),
                                                  Expanded(
                                                    child: SizedBox.expand(
                                                      child: badges[i],
                                                    ),
                                                  ),
                                                ],
                                              ],
                                            )
                                            : Column(
                                              children: [
                                                for (
                                                  var i = 0;
                                                  i < badges.length;
                                                  i++
                                                ) ...[
                                                  if (i > 0)
                                                    const SizedBox(height: 6),
                                                  Expanded(child: badges[i]),
                                                ],
                                              ],
                                            ),
                                  ),
                                  const SizedBox(height: 12),
                                  SizedBox(
                                    key: const ValueKey(
                                      'monitor-controls-slot',
                                    ),
                                    height: landscape ? 48 : 104,
                                    child:
                                        landscape
                                            ? Row(
                                              children: [
                                                Expanded(flex: 3, child: stop),
                                                const SizedBox(width: 8),
                                                Expanded(
                                                  flex: 2,
                                                  child: reconnect,
                                                ),
                                                const SizedBox(width: 8),
                                                Expanded(child: back),
                                              ],
                                            )
                                            : Column(
                                              children: [
                                                SizedBox(
                                                  width: double.infinity,
                                                  height: 48,
                                                  child: stop,
                                                ),
                                                const SizedBox(height: 8),
                                                Row(
                                                  children: [
                                                    Expanded(child: reconnect),
                                                    const SizedBox(width: 8),
                                                    Expanded(child: back),
                                                  ],
                                                ),
                                              ],
                                            ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        ),
  );
}
