import 'package:flutter/material.dart';

/// Approved musical voice roles, shared with the Mac musical palette.
/// Shadow voices retain their established distinct colors and identities.
const choirPartColors = <String, Color>{
  'soprano_l1': Color(0xFFFF0077),
  'soprano_l2': Color(0xFFFFB0CA),
  'alto_l1': Color(0xFFAC6BF1),
  'alto_l2': Color(0xFF5300F1),
  'tenor_l': Color(0xFFA8F1F1),
  'bass_l': Color(0xFF00FFCC),
  'soprano_shadow': Color(0xFFFF375F),
  'alto_shadow': Color(0xFFDB34F2),
  'baritone_shadow': Color.fromRGBO(191, 166, 255, 1),
};
Color choirPartColor(String part) => choirPartColors[part] ?? Colors.white;

/// Dark indigo stays exact in swatches/notes; use white for readable labels
/// on the dark app surface rather than changing the approved brand color.
Color choirPartLabelColor(String part) {
  final color = choirPartColor(part);
  return color.computeLuminance() < .18 ? Colors.white : color;
}

/// Legacy musical lane IDs and order; spatial lights remain separate below.
const lightLaneLabels = <String, String>{
  'soprano_l1': 'Sop L1',
  'soprano_l2': 'Sop L2',
  'alto_l1': 'Alto L1',
  'alto_l2': 'Alto L2',
  'tenor_l': 'Ten L1',
  'bass_l': 'Bass L2',
};
const lightLaneColors = <String, Color>{
  'soprano_l1': Color(0xFFFF0077),
  'soprano_l2': Color(0xFFFFB0CA),
  'alto_l1': Color(0xFFAC6BF1),
  'alto_l2': Color(0xFF5300F1),
  'tenor_l': Color(0xFFA8F1F1),
  'bass_l': Color(0xFF00FFCC),
};
const spatialLightLaneLabels = <String, String>{
  'zone_1': 'Light 1',
  'zone_2': 'Light 2',
  'zone_3': 'Light 3',
  'zone_4': 'Light 4',
  'zone_5': 'Light 5',
  'zone_6': 'Light 6',
};
// Mac SpatialLightLane styling: white lights, independent of musical colors.
const spatialLightLaneColors = <String, Color>{
  'zone_1': Colors.white,
  'zone_2': Colors.white,
  'zone_3': Colors.white,
  'zone_4': Colors.white,
  'zone_5': Colors.white,
  'zone_6': Colors.white,
};
Color lightLaneColor(String lane) =>
    spatialLightLaneColors[lane] ?? lightLaneColors[lane] ?? Colors.white;

/// Responsive port of the Mac LightLaneLegendBar; no playback state or timers.
class LightLaneLegend extends StatelessWidget {
  const LightLaneLegend({super.key, this.compact = false});
  final bool compact;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, space) {
      final labels = Map<String, String>.fromEntries(
        [
          'alto_l1',
          'alto_l2',
          'bass_l',
          'tenor_l',
          'soprano_l1',
          'soprano_l2',
        ].map((part) => MapEntry(part, lightLaneLabels[part]!)),
      );
      final enlargedText = MediaQuery.textScalerOf(context).scale(1) > 1.3;
      if (compact && !enlargedText) {
        return Semantics(
          label: 'Six musical voice-part colors',
          container: true,
          child: Container(
            key: const ValueKey('light-lane-legend'),
            color: const Color(0xFF010202),
            child: Row(
              children: [
                for (final entry in labels.entries)
                  Expanded(
                    child: Container(
                      key: ValueKey('legend-${entry.key}'),
                      color: const Color(0xFF000101),
                      child: Row(
                        children: [
                          Container(
                            key: ValueKey('legend-swatch-${entry.key}'),
                            width: 4,
                            height: 8,
                            color: lightLaneColor(entry.key),
                          ),
                          const SizedBox(width: 2),
                          Text(
                            entry.value,
                            style: const TextStyle(
                              fontSize: 10,
                              height: 1.2,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      }
      final scale = space.maxWidth < 600 ? .5 : .75;
      final columns = enlargedText
          ? (space.maxWidth >= 600 ? 6 : space.maxWidth >= 400 ? 3 : 2)
          : (space.maxWidth < 260 ? 3 : 6);
      final entries = labels.entries.toList();
      Widget card(MapEntry<String, String> entry) => Expanded(
        child: Semantics(
          label: entry.value,
          excludeSemantics: true,
          child: Container(
            key: ValueKey('legend-${entry.key}'),
            decoration: BoxDecoration(
              color: const Color(0xFF000101),
              borderRadius: BorderRadius.circular(8 * scale),
              border: Border.all(
                color: choirPartColor(entry.key),
                width: 2 * scale,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  key: ValueKey('legend-swatch-${entry.key}'),
                  height: 12 * scale,
                  color: choirPartColor(entry.key),
                ),
                ConstrainedBox(
                  constraints: BoxConstraints(minHeight: 40 * scale),
                  child: Center(
                    child: Text(
                      entry.value,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 20 * scale,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      return Semantics(
        label: 'Six musical voice-part colors',
        container: true,
        child: Container(
          key: const ValueKey('light-lane-legend'),
          padding: EdgeInsets.all(12 * scale),
          decoration: BoxDecoration(
            color: const Color(0xFF010202),
            borderRadius: BorderRadius.circular(12 * scale),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'MUSICAL VOICE PARTS',
                style: TextStyle(
                  fontSize: 10,
                  height: 1.2,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              SizedBox(height: 8 * scale),
              for (var row = 0; row < entries.length ~/ columns; row++) ...[
                if (row > 0) SizedBox(height: 10 * scale),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var column = 0; column < columns; column++) ...[
                      if (column > 0) SizedBox(width: 10 * scale),
                      card(entries[row * columns + column]),
                    ],
                  ],
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}
