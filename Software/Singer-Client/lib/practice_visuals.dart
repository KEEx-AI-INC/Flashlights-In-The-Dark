import 'spatial_light_plan.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'choir_palette.dart';
import 'local_preview.dart';

/// A min/max envelope of the verified Cantamus asset, precomputed off-device.
class PracticeWaveform {
  PracticeWaveform.fromJson(Map json, this.binsPerSecond)
    : asset = json['file'] as String,
      sha256 = json['sha256'] as String,
      offset = (json['offsetSeconds'] as num).toDouble(),
      duration = (json['durationSeconds'] as num).toDouble(),
      magnitude = (json['peakMagnitude'] as num).toDouble(),
      peaks = (json['peaks'] as List).cast<List>();
  final String asset, sha256;
  final double offset, duration, magnitude, binsPerSecond;
  final List<List> peaks;
  double binTime(int index) => offset + index / binsPerSecond;
}

/// Review-only score data. Never participates in OSC or native audio scheduling.
class PracticeTimeline {
  PracticeTimeline.fromJson(
    Map<String, dynamic> json, {
    this.waveforms = const {},
  }) : lanes = (json['lanes'] as List).cast<Map>(),
       notes = (json['notes'] as List).cast<List>() {
    for (final note in notes) {
      final part = note[3] as String;
      final pitch = (note[2] as num).toInt();
      (notesByPart[part] ??= []).add(note);
      if (minimumPitch[part] == null || pitch < minimumPitch[part]!) {
        minimumPitch[part] = pitch;
      }
      if (maximumPitch[part] == null || pitch > maximumPitch[part]!) {
        maximumPitch[part] = pitch;
      }
    }
  }
  final Map<String, PracticeWaveform> waveforms;
  final List<Map> lanes;
  final List<List> notes;
  final Map<String, List<List>> notesByPart = {};
  final Map<String, int> minimumPitch = {}, maximumPitch = {};
}

class PracticeVisuals extends StatefulWidget {
  const PracticeVisuals({
    super.key,
    required this.preview,
    this.bundle,
    this.height = 208,
  });
  final LocalPreviewController preview;
  final AssetBundle? bundle;
  final double height;
  @override
  State<PracticeVisuals> createState() => _PracticeVisualsState();
}

class _PracticeVisualsState extends State<PracticeVisuals>
    with TickerProviderStateMixin {
  Ticker? _ticker;
  PracticeTimeline? _timeline;
  bool _loading = false;
  SpatialLightPlan? _displayPlan, _previewPlan;
  PracticeTimeline? _displayBase, _spatialTimeline;
  PracticeTimeline get _displayTimeline {
    final base = _timeline ?? _placeholder;
    final plan = widget.preview.spatialLightPlan ?? _previewPlan;
    if (plan == null) return base;
    if (_displayPlan != plan || _displayBase != base) {
      _displayPlan = plan;
      _displayBase = base;
      _spatialTimeline = PracticeTimeline.fromJson({
        'lanes': plan.visualLanes,
        'notes': base.notes,
      }, waveforms: base.waveforms);
    }
    return _spatialTimeline!;
  }

  double _frameSeconds = 0;
  static final _placeholder = PracticeTimeline.fromJson({
    'lanes': [
      for (final entry in spatialLightLaneLabels.entries)
        {'key': entry.key, 'label': entry.value, 'spans': <List>[]},
    ],
    'notes': <List>[],
  });
  @override
  void initState() {
    super.initState();
    widget.preview.addListener(_changed);
    widget.preview.drainVisualization = _drain;
    _changed();
  }

  Future<void> _load() async {
    if (_loading || _timeline != null) return;
    _loading = true;
    try {
      final bundle = widget.bundle ?? widget.preview.bundle;
      final bytes = await Future.wait([
        bundle.load('assets/practice_visuals.json'),
        bundle.load('assets/practice_waveforms.json'),
        bundle.load(SpatialLightPlan.asset),
      ]);
      // Do not decode or prepare render data after live takeover.
      if (!mounted || !widget.preview.visualizationActive) return;
      final planBytes = bytes[2];
      final plan = SpatialLightPlan.decode(
        planBytes.buffer.asUint8List(
          planBytes.offsetInBytes,
          planBytes.lengthInBytes,
        ),
      );
      final decoded =
          bytes
              .take(2)
              .map(
                (data) => jsonDecode(
                  utf8.decode(
                    data.buffer.asUint8List(
                      data.offsetInBytes,
                      data.lengthInBytes,
                    ),
                  ),
                ),
              )
              .toList();
      final waveformData = decoded[1] as Map;
      final platform =
          (waveformData['platforms'] as Map)[Platform.isAndroid
                  ? 'android'
                  : 'ios']
              as Map;
      final timeline = PracticeTimeline.fromJson(
        decoded[0],
        waveforms: {
          for (final entry in platform.entries)
            entry.key as String: PracticeWaveform.fromJson(
              entry.value,
              (waveformData['binsPerSecond'] as num).toDouble(),
            ),
        },
      );
      setState(() {
        _timeline = timeline;
        _previewPlan = plan;
      });
    } catch (_) {
      // Retain the static scaffold; audio and live control are independent.
    } finally {
      _loading = false;
    }
  }

  void _changed() {
    if (widget.preview.visualizationActive) {
      _load();
      _ticker ??= createTicker((_) {
        if (!widget.preview.visualizationActive) {
          _stopTicker();
          return;
        }
        setState(() => _frameSeconds = widget.preview.playbackPosition);
      })..start();
    } else {
      _stopTicker();
      if (widget.preview.available && mounted) {
        setState(() => _frameSeconds = widget.preview.position);
      }
    }
  }

  bool _stopTicker() {
    final ticker = _ticker;
    _ticker = null;
    ticker?.dispose();
    return ticker != null;
  }

  Future<void> _drain() async {
    final wasAnimating = _stopTicker();
    if (!mounted || !wasAnimating) return;
    // Freeze the last frame in the same rectangle before live audio proceeds.
    setState(() {});
    await WidgetsBinding.instance.endOfFrame;
  }

  @override
  void dispose() {
    widget.preview.removeListener(_changed);
    if (widget.preview.drainVisualization == _drain) {
      widget.preview.drainVisualization = null;
    }
    _stopTicker();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label:
        'Private practice: six light lanes, a dedicated Your part score lane, and the score piano roll. '
        '${widget.preview.state.singerPart.value} is highlighted. The picture moves only during preview.',
    child: RepaintBoundary(
      child: SizedBox(
        key: const ValueKey('practice-frame'),
        width: double.infinity,
        height: widget.height * MediaQuery.textScalerOf(context).scale(1),
        child: CustomPaint(
          key: const ValueKey('practice-painter'),
          painter: PracticePainter(
            timeline: _displayTimeline,
            lightLane: widget.preview.spatialLightLane,
            seconds: _frameSeconds,
            part: widget.preview.state.singerPart.value,
            textScaler: MediaQuery.textScalerOf(context),
            compactLights: widget.height < 200,
          ),
        ),
      ),
    ),
  );
}

class PracticePainter extends CustomPainter {
  PracticePainter({
    required this.timeline,
    required this.seconds,
    required this.part,
    this.textScaler = TextScaler.noScaling,
    this.compactLights = false,
    this.lightLane,
  });
  final PracticeTimeline timeline;
  final double seconds;
  final String part;
  final String? lightLane;
  final TextScaler textScaler;
  final bool compactLights;
  List<List> get selectedNotes => timeline.notesByPart[part] ?? const [];
  PracticeWaveform? get selectedWaveform => timeline.waveforms[part];
  double waveformBinX(int index, Size size) {
    final gutter = textScaler.scale(78);
    final width = (size.width - gutter).clamp(1.0, double.infinity);
    return gutter +
        width * .25 +
        (selectedWaveform!.binTime(index) - seconds) * width / 12;
  }

  int get selectedLowPitch => (timeline.minimumPitch[part] ?? 49) - 1;
  int get selectedHighPitch => (timeline.maximumPitch[part] ?? 71) + 1;
  double get selectedTop => textScaler.scale(compactLights ? 48 : 90);
  double get selectedHeight => textScaler.scale(80);
  Rect selectedNoteRect(List note, Size size) {
    final labelWidth = textScaler.scale(78);
    final width = (size.width - labelWidth).clamp(1.0, double.infinity);
    final head = labelWidth + width * .25;
    final row = selectedHeight / (selectedHighPitch - selectedLowPitch + 1);
    return Rect.fromLTRB(
      (head + ((note[0] as num) - seconds) * width / 12).clamp(
        labelWidth,
        size.width,
      ),
      selectedTop + (selectedHighPitch - (note[2] as num)) * row + .5,
      (head + ((note[1] as num) - seconds) * width / 12).clamp(
        labelWidth,
        size.width,
      ),
      selectedTop + (selectedHighPitch - (note[2] as num) + 1) * row - .5,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    final labelWidth = textScaler.scale(78);
    final width = (size.width - labelWidth).clamp(1.0, double.infinity);
    final head = labelWidth + width * .25;
    final px = width / 12; // Three seconds behind; nine seconds ahead.
    final laneHeight = textScaler.scale(14);
    final paint = Paint();
    for (var i = 0; i < timeline.lanes.length; i++) {
      final lane = timeline.lanes[i];
      final key = lane['key'] as String;
      final column = compactLights ? i ~/ 3 : 0;
      final cellWidth = compactLights ? (size.width - 8) / 2 : size.width;
      final laneX = column * (cellWidth + 8);
      final laneWidth = (cellWidth - labelWidth).clamp(1.0, double.infinity);
      final laneHead = laneX + labelWidth + laneWidth * .25;
      final lanePx = laneWidth / 12;
      final laneStart = laneX + labelWidth;
      final laneEnd = laneX + cellWidth;
      final y = (compactLights ? i % 3 : i) * laneHeight;
      const color = Colors.white;
      final label = TextPainter(
        text: TextSpan(
          text: 'Light ${i + 1}',
          style: TextStyle(
            fontSize: 14,
            height: 1,
            fontFamily: 'Roboto',
            color: color.computeLuminance() < .18 ? Colors.white : color,
            fontWeight: key == lightLane ? FontWeight.bold : FontWeight.normal,
          ),
        ),
        textScaler: textScaler,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: labelWidth);
      label.paint(canvas, Offset(laneX, y));
      canvas.drawRect(
        Rect.fromLTWH(laneStart, y + 1, laneWidth, laneHeight - 2),
        paint..color = const Color(0xFF303641),
      );
      for (final raw in lane['spans'] as List) {
        final span = raw as List;
        final start = (span[0] as num).toDouble();
        final end = (span[1] as num).toDouble();
        if (end < seconds - 3) continue;
        if (start > seconds + 9) break;
        final x = laneHead + (start - seconds) * lanePx;
        canvas.drawRect(
          Rect.fromLTRB(
            x.clamp(laneStart, laneEnd),
            y + 1,
            (laneHead + (end - seconds) * lanePx).clamp(laneStart, laneEnd),
            y + laneHeight - 1,
          ),
          paint
            ..color = color.withValues(
              alpha: (.12 + .88 * (span[2] as num)).clamp(0, 1).toDouble(),
            ),
        );
      }
    }
    if (compactLights) {
      final cellWidth = (size.width - 8) / 2;
      for (var column = 0; column < 2; column++) {
        final x =
            column * (cellWidth + 8) +
            labelWidth +
            (cellWidth - labelWidth) * .25;
        canvas.drawLine(
          Offset(x, 0),
          Offset(x, laneHeight * 3),
          Paint()
            ..color = Colors.white
            ..strokeWidth = 1.5,
        );
      }
    }
    final selectedColor = choirPartColor(part);
    final selectedLabel = TextPainter(
      text: TextSpan(
        text: 'Your part',
        style: TextStyle(
          fontSize: 14,
          fontFamily: 'Roboto',
          color: choirPartLabelColor(part),
          fontWeight: FontWeight.bold,
        ),
      ),
      textScaler: textScaler,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: labelWidth);
    selectedLabel.paint(canvas, Offset(0, selectedTop));
    final selectedRect = Rect.fromLTWH(
      labelWidth,
      selectedTop,
      width,
      selectedHeight,
    );
    canvas.drawRect(
      selectedRect,
      paint..color = selectedColor.withValues(alpha: .12),
    );
    canvas.drawRect(
      selectedRect,
      Paint()
        ..color = selectedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    final selectedRow =
        selectedHeight / (selectedHighPitch - selectedLowPitch + 1);
    for (var pitch = selectedLowPitch; pitch <= selectedHighPitch; pitch++) {
      final y = selectedTop + (selectedHighPitch - pitch) * selectedRow;
      final black = [1, 3, 6, 8, 10].contains(pitch % 12);
      canvas.drawRect(
        Rect.fromLTWH(labelWidth - 9, y, black ? 5 : 8, selectedRow),
        paint
          ..color = black ? const Color(0xFF596170) : const Color(0xFFD0D6E3),
      );
      if (black) {
        canvas.drawRect(
          Rect.fromLTWH(labelWidth, y, width, selectedRow),
          paint..color = const Color(0xFF303641),
        );
      }
      if (pitch % 12 == 0 && y > selectedTop + textScaler.scale(30)) {
        final octave = TextPainter(
          text: TextSpan(
            text: 'C${pitch ~/ 12 - 1}',
            style: const TextStyle(
              fontSize: 14,
              fontFamily: 'Roboto',
              color: Color(0xFFD0D6E3),
            ),
          ),
          textScaler: textScaler,
          textDirection: TextDirection.ltr,
        )..layout();
        octave.paint(canvas, Offset(0, y + selectedRow - octave.height));
      }
    }
    // Real stem amplitude stays subordinate to the opaque pitched notes.
    final waveform = selectedWaveform;
    if (waveform != null) {
      final first = ((seconds - 3 - waveform.offset) * waveform.binsPerSecond)
          .floor()
          .clamp(0, waveform.peaks.length);
      final last = ((seconds + 9 - waveform.offset) * waveform.binsPerSecond)
          .ceil()
          .clamp(0, waveform.peaks.length);
      if (last > first) {
        final path = Path();
        final middle = selectedTop + selectedHeight / 2;
        final scale = selectedHeight * .44 / waveform.magnitude;
        for (var i = first; i < last; i++) {
          final x = waveformBinX(i, size).clamp(labelWidth, size.width);
          final y = middle - (waveform.peaks[i][1] as num) * scale;
          if (i == first) {
            path.moveTo(x, y);
          } else {
            path.lineTo(x, y);
          }
        }
        for (var i = last - 1; i >= first; i--) {
          path.lineTo(
            waveformBinX(i, size).clamp(labelWidth, size.width),
            middle - (waveform.peaks[i][0] as num) * scale,
          );
        }
        path.close();
        canvas.drawPath(
          path,
          Paint()..color = selectedColor.withValues(alpha: .16),
        );
      }
    }
    for (final note in selectedNotes) {
      final start = (note[0] as num).toDouble();
      final end = (note[1] as num).toDouble();
      if (end < seconds - 3) continue;
      if (start > seconds + 9) break;
      canvas.drawRect(
        selectedNoteRect(note, size),
        paint..color = selectedColor,
      );
    }
    canvas.drawRect(
      selectedRect,
      Paint()
        ..color = selectedColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
    final top = selectedTop + selectedHeight + textScaler.scale(10);
    final noteHeight = (size.height - top) / 48;
    double lastLabelTop = size.height;
    for (var midi = 36; midi < 84; midi++) {
      final black = [1, 3, 6, 8, 10].contains(midi % 12);
      canvas.drawRect(
        Rect.fromLTWH(
          labelWidth - 9,
          top + (83 - midi) * noteHeight,
          black ? 5 : 8,
          noteHeight,
        ),
        paint
          ..color = black ? const Color(0xFF596170) : const Color(0xFFD0D6E3),
      );
      if (midi % 12 == 0) {
        final label = TextPainter(
          text: TextSpan(
            text: 'C${midi ~/ 12 - 1}',
            style: const TextStyle(
              fontSize: 14,
              fontFamily: 'Roboto',
              color: Color(0xFFD0D6E3),
            ),
          ),
          textScaler: textScaler,
          textDirection: TextDirection.ltr,
        )..layout();
        final y = (top + (83 - midi) * noteHeight - label.height + noteHeight)
            .clamp(
              top,
              (size.height - label.height).clamp(top, double.infinity),
            );
        // Thin octave tick labels when the piano roll is short; never reduce
        // their font size or discard notes. All 48 pitch rows remain visible.
        if (y + label.height <= lastLabelTop &&
            y + label.height <= size.height) {
          label.paint(canvas, Offset(0, y));
          lastLabelTop = y;
        }
      }
      if ([1, 3, 6, 8, 10].contains(midi % 12)) {
        canvas.drawRect(
          Rect.fromLTWH(
            labelWidth,
            top + (83 - midi) * noteHeight,
            width,
            noteHeight,
          ),
          paint..color = const Color(0xFF303641),
        );
      }
    }
    for (final note in timeline.notes) {
      final start = (note[0] as num).toDouble();
      final end = (note[1] as num).toDouble();
      if (end < seconds - 3) continue;
      if (start > seconds + 9) break;
      final lane = note[3] as String;
      canvas.drawRect(
        Rect.fromLTRB(
          (head + (start - seconds) * px).clamp(labelWidth, size.width),
          top + (83 - (note[2] as num)) * noteHeight,
          (head + (end - seconds) * px).clamp(labelWidth, size.width),
          top + (84 - (note[2] as num)) * noteHeight,
        ),
        paint
          ..color = choirPartColor(
            lane,
          ).withValues(alpha: lane == part ? 1 : .45),
      );
    }
    canvas.drawLine(
      Offset(head, compactLights ? selectedTop : 0),
      Offset(head, size.height),
      paint
        ..color = Colors.white
        ..strokeWidth = 1.5,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(PracticePainter oldDelegate) =>
      oldDelegate.seconds != seconds ||
      oldDelegate.part != part ||
      oldDelegate.lightLane != lightLane ||
      oldDelegate.timeline != timeline ||
      oldDelegate.textScaler != textScaler ||
      oldDelegate.compactLights != compactLights;
}
