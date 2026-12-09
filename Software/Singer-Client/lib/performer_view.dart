import 'live_tap_monitor_view.dart';
import 'package:flutter/foundation.dart';
import 'live_tap.dart';
import 'performance_monitor_view.dart';
import 'local_preview.dart';
import 'package:flutter/material.dart';
import 'choir_palette.dart';
import 'practice_visuals.dart';
import 'model/client_state.dart';
import 'network/osc_listener.dart';

/// Singer-facing status only. The Mac remains the transport authority.
class PerformerView extends StatelessWidget {
  const PerformerView({
    super.key,
    required this.state,
    required this.onReconnect,
    required this.onStop,
    this.refreshing = false,
    this.onSaveIdentity,
    this.preview,
    this.discoveryHealth,
  });
  final ClientState state;
  final VoidCallback onReconnect;
  final Future<void> Function() onStop;
  final bool refreshing;
  final Future<void> Function()? onSaveIdentity;
  final LocalPreviewController? preview;
  final ValueListenable<String>? discoveryHealth;
  ValueListenable<String> get _discoveryHealth => discoveryHealth ?? OscListener.instance.discoveryHealth;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([
      LiveTapController.instance,
      state.connected,
      _discoveryHealth,
      state.myIndex,
      state.runtimePackage,
      state.preparation,
      state.stopped,
      state.testMode,
      state.flashOn,
      state.audioPlaying,
      state.cueRoutingIssue,
      state.singerName,
      state.singerPart,
      state.singerSeat,
      state.singerRoster,
      state.claimedSeat,
      preview ?? LocalPreviewController.instance,
    ]),
    builder: (context, _) {
      final tapMonitor = LiveTapController.instance;
      if (tapMonitor.ownsOutput && tapMonitor.monitorVisible) {
        return LiveTapMonitorView(controller: tapMonitor);
      }
      final connected = state.connected.value;
      final stopped = state.stopped.value;
      final testing = state.testMode.value;
      final preparation = state.preparation.value;
      final active = state.flashOn.value || state.audioPlaying.value;
      // These are operator preparation prompts, not phone faults. Keep all
      // other diagnostics (including failed preparation) visible to singers.
      final awaitingPreparation =
          preparation.status == 'preparing' &&
          (preparation.issue == 'Prepare a section on the Mac.' ||
              preparation.issue ==
                  'Seat changed. Prepare this seat on the Mac.');
      final issue =
          state.cueRoutingIssue.value ??
          (awaitingPreparation ? null : preparation.issue);
      final needsAttention = issue != null || preparation.status == 'failed';
      final ready = preparation.status == 'ready' && issue == null;
      final title =
          LiveTapController.instance.ownsOutput ? 'Live Tap' : stopped
              ? 'Stopped safely'
              : needsAttention
              ? 'Needs attention'
              : !connected
              ? 'Waiting to connect'
              : testing
              ? 'Phone check'
              : active
              ? 'Following the music'
              : ready
              ? 'Ready for your cue'
              : 'Connected · standing by';
      final detail =
          LiveTapController.instance.ownsOutput ? LiveTapController.instance.status : stopped
              ? 'Your phone will stay quiet until the operator starts a fresh session.'
              : needsAttention
              ? 'Please ask the operator to check this phone before continuing.'
              : !connected
              ? 'Your phone is connecting to the Flashlights controller on the operator’s Mac. Once connected, this app will receive the cues for the performance.'
              : testing
              ? 'The operator is checking this phone. This is a test, not the performance.'
              : active
              ? 'Sound and light are being controlled from the Mac.'
              : ready
              ? 'No need to press Play. Keep this screen open and follow your conductor.'
              : 'The Flashlights controller is connected. Waiting for the operator to prepare your sound and light.';
      final accent =
          stopped || needsAttention
              ? const Color(0xFFFFC477)
              : connected
              ? const Color(0xFF83E0C1)
              : const Color(0xFFCBB9FF);
      final audition = preview ?? LocalPreviewController.instance;
      return Scaffold(
        resizeToAvoidBottomInset: false,
        backgroundColor: const Color(0xFF10131C),
        body: PerformanceMonitorView(
          state: state,
          onStop: onStop,
          onReconnect: onReconnect,
          child: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: double.infinity,
                  maxHeight: double.infinity,
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final compact = constraints.maxHeight < 760;
                    final landscape =
                        constraints.maxHeight < 440 &&
                        constraints.maxWidth >= 500;
                    final statusBody = TextPainter(
                      text: TextSpan(
                        text:
                            'Your phone is connecting to the Flashlights controller on the operator’s Mac. Once connected, this app will receive the cues for the performance.',
                        style: Theme.of(context).textTheme.bodyMedium!.copyWith(
                          fontSize: compact ? 11 : 14,
                          height: compact ? 1.1 : 1.25,
                        ),
                      ),
                      textScaler: MediaQuery.textScalerOf(context),
                      textDirection: TextDirection.ltr,
                    )..layout(
                      maxWidth: (constraints.maxWidth - 24 - (compact ? 8 : 20))
                          .clamp(1, double.infinity),
                    );
                    final statusHeight =
                        statusBody.height +
                        MediaQuery.textScalerOf(
                          context,
                        ).scale(compact ? 22 : 30) +
                        (compact ? 16 : 36);
                    final tinyPortrait =
                        constraints.maxWidth < 360 && !landscape;
                    final sections = <Widget>[
                      SizedBox(
                        height: MediaQuery.textScalerOf(context).scale(20).clamp(30.0, double.infinity),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                'Flashlights in the Dark',
                                style: TextStyle(
                                  fontSize: compact ? 16 : 20,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Performance mode and status',
                              icon: Icon(
                                tapMonitor.supported ? Icons.touch_app_outlined : Icons.info_outline,
                                size: 21,
                              ),
                              onPressed: () => showDialog<void>(context: context, builder: (dialogContext) => AnimatedBuilder(
                                animation: LiveTapController.instance,
                                builder: (context, child) {
                                  final tap = LiveTapController.instance;
                                  return AlertDialog(
                                    title: Text(tap.supported ? 'Live Tap' : 'Fixed Tempo'),
                                    content: Text(tap.supported
                                        ? tap.status
                                        : 'For rehearsal with the operator, this phone follows the fixed score tempo. Practice works without the Mac.'),
                                    actions: [
                                      if (tap.supported) TextButton(
                                        onPressed: () async {
                                          try {
                                            if (tap.ownsOutput) { await tap.exit(); }
                                            else { await OscListener.instance.enterLiveTap(); }
                                          } catch (error) {
                                            if (dialogContext.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$error')));
                                          }
                                        },
                                        child: Text(tap.ownsOutput ? 'Exit to fixed tempo' : 'Enter Live Tap'),
                                      ),
                                      TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Close')),
                                    ],
                                  );
                                },
                              )),
                            ),
                            if (!connected)
                              IconButton(
                                tooltip:
                                    refreshing
                                        ? 'Reconnecting…'
                                        : 'Try connection again',
                                padding: EdgeInsets.zero,
                                onPressed: refreshing ? null : onReconnect,
                                icon: const Icon(Icons.refresh, size: 21),
                              ),
                            IconButton(
                              tooltip: 'Stop this phone',
                              onPressed: () async {
                                try {
                                  await onStop();
                                } catch (_) {
                                  if (context.mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text(
                                          'Could not confirm all outputs stopped. Ask the operator for help.',
                                        ),
                                      ),
                                    );
                                  }
                                }
                              },
                              icon: const Icon(
                                Icons.stop_circle_outlined,
                                size: 18,
                              ),
                            ),
                          ],
                        ),
                      ),
                      SingerIdentityForm(
                        key: GlobalObjectKey(state),
                        state: state,
                        compactRow: constraints.maxWidth < 500 && !landscape,
                        denseRow: tinyPortrait,
                        onSave: () async {
                          await audition.stop(reset: true);
                          await (onSaveIdentity ??
                              OscListener.instance.announcePresence)();
                        },
                      ),
                      Semantics(
                        liveRegion: true,
                        child: Container(
                          margin: EdgeInsets.symmetric(
                            vertical: compact ? 2 : 6,
                          ),
                          padding: EdgeInsets.all(
                            tinyPortrait
                                ? 2
                                : compact
                                ? 4
                                : 10,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFF1C2230),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: TextStyle(
                                  color: accent,
                                  fontSize: compact ? 16 : 21,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                !connected && _discoveryHealth.value != 'Discovery stopped'
                                    ? '${_discoveryHealth.value}. Playback requires a fresh controller preparation.'
                                    : detail,
                                style: TextStyle(
                                  fontSize: compact ? 11 : 14,
                                  height: compact ? 1.1 : 1.25,
                                  color: const Color(0xFFD0D6E3),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      _PreviewControls(
                        preview: audition,
                        compact: compact,
                        denseLandscape: landscape,
                      ),
                    ];
                    if (MediaQuery.textScalerOf(context).scale(1) > 1.3) {
                      return SingleChildScrollView(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            ...sections,
                            const LightLaneLegend(),
                            PracticeVisuals(preview: audition, height: 240),
                          ],
                        ),
                      );
                    }
                    final content = Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        sections[0],
                        if (landscape)
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      sections[1],
                                      Expanded(
                                        child: Align(
                                          alignment: Alignment.topCenter,
                                          child: sections[2],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [sections[3]],
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      const LightLaneLegend(),
                                      Expanded(
                                        child: LayoutBuilder(
                                          builder:
                                              (context, space) =>
                                                  PracticeVisuals(
                                                    preview: audition,
                                                    height:
                                                        space.maxHeight /
                                                        MediaQuery.textScalerOf(
                                                          context,
                                                        ).scale(1),
                                                  ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          )
                        else ...[
                          sections[1],
                          SizedBox(
                            height: statusHeight - (tinyPortrait ? 4 : 0),
                            child: sections[2],
                          ),
                          sections[3],
                          LightLaneLegend(compact: tinyPortrait),
                          Expanded(
                            child: LayoutBuilder(
                              builder:
                                  (context, space) => PracticeVisuals(
                                    preview: audition,
                                    height:
                                        space.maxHeight /
                                        MediaQuery.textScalerOf(
                                          context,
                                        ).scale(1),
                                  ),
                            ),
                          ),
                        ],
                      ],
                    );
                    return Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 0,
                      ),
                      child: content,
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _PreviewControls extends StatelessWidget {
  const _PreviewControls({
    required this.preview,
    required this.compact,
    this.denseLandscape = false,
  });
  final bool denseLandscape;
  final LocalPreviewController preview;
  final bool compact;
  Widget _transportButton(
    String label,
    IconData icon,
    Future<void> Function() action, {
    bool prominent = false,
  }) => Flexible(
    flex: prominent ? 3 : 1,
    child: IconButton(
      tooltip: label,
      padding: EdgeInsets.zero,
      onPressed:
          preview.available || (label == 'Stop preview' && preview.playing)
              ? () async {
                try {
                  await action();
                } catch (_) {
                  /* controller exposes errors */
                }
              }
              : null,
      icon:
          prominent
              ? Container(
                width: 60,
                height: 60,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color:
                      preview.available
                          ? choirPartColor(preview.state.singerPart.value)
                          : const Color(0xFF596170),
                ),
                child: Icon(
                  preview.playing || preview.preparing
                      ? Icons.pause
                      : Icons.play_arrow,
                  size: 36,
                  color:
                      ThemeData.estimateBrightnessForColor(
                                choirPartColor(preview.state.singerPart.value),
                              ) ==
                              Brightness.dark
                          ? Colors.white
                          : const Color(0xFF10131C),
                ),
              )
              : Icon(icon, size: 24),
    ),
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        height: 84,
        decoration: BoxDecoration(
          color: const Color(0xFF252D3B),
          border: Border.all(color: const Color(0xFF596170)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          children: [
            const SizedBox(
              height: 24,
              child: Text(
                'Preview your sound',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ),
            Expanded(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  _transportButton(
                    'Go to beginning',
                    Icons.skip_previous,
                    () => preview.seek(0),
                  ),
                  _transportButton(
                    'Rewind 10 seconds',
                    Icons.fast_rewind,
                    () => preview.seek(preview.playbackPosition - 10),
                  ),
                  _transportButton(
                    preview.playing || preview.preparing
                        ? 'Pause preview'
                        : 'Play preview',
                    preview.playing || preview.preparing
                        ? Icons.pause_circle_filled
                        : Icons.play_circle_fill,
                    preview.toggle,
                    prominent: true,
                  ),
                  _transportButton(
                    'Stop preview',
                    Icons.stop,
                    () => preview.stop(reset: true),
                  ),
                  _transportButton(
                    'Fast forward 10 seconds',
                    Icons.fast_forward,
                    () => preview.seek(preview.playbackPosition + 10),
                  ),
                  _transportButton(
                    'Go to end',
                    Icons.skip_next,
                    preview.seekEnd,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 4),
      for (final entry
          in const {
            'primers': 'Primer tones',
            'cantamus': 'Cantamus',
            'electronics': 'Supporting electronics',
            'metronome': 'Metronome',
            'reference': 'Full reference audio',
          }.entries)
        SizedBox(
          height:
              denseLandscape
                  ? 28
                  : compact
                  ? 20
                  : 30,
          child: Flex(
            direction: Axis.horizontal,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: denseLandscape ? 108 : 132,
                child: Text(
                  entry.value,
                  style: const TextStyle(fontSize: 12, height: 1),
                ),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  child: Slider(
                    activeColor: choirPartColor(preview.state.singerPart.value),
                    key: ValueKey('preview-${entry.key}'),
                    value: preview.levels[entry.key]!,
                    semanticFormatterCallback:
                        (value) =>
                            '${entry.value} preview ${(value * 100).round()} percent',
                    onChanged:
                        preview.componentAvailable(entry.key)
                            ? (value) => preview.setLevel(entry.key, value)
                            : null,
                  ),
                ),
              ),
            ],
          ),
        ),
      SizedBox(
        height:
            (denseLandscape ? 40 : 26.4) *
            MediaQuery.textScalerOf(context).scale(1),
        child: Text(
          preview.error ??
              (preview.preparing
                  ? 'Preparing your preview…'
                  : !preview.available
                  ? 'Live control is active. Preview is paused.'
                  : preview.availabilityNote ??
                      'Preview only. Live levels come from the Mac during performance.'),
          style: TextStyle(
            fontSize: 11,
            height: 1.2,
            color:
                preview.error == null
                    ? const Color(0xFF9FAABE)
                    : const Color(0xFFFFC477),
          ),
        ),
      ),
    ],
  );
}

/// The same saved rehearsal identity, editable directly on the launch screen.
class SingerIdentityForm extends StatefulWidget {
  const SingerIdentityForm({
    super.key,
    required this.state,
    required this.onSave,
    this.compactRow = false,
    this.denseRow = false,
  });
  final ClientState state;
  final Future<void> Function() onSave;
  final bool compactRow;
  final bool denseRow;
  @override
  State<SingerIdentityForm> createState() => _SingerIdentityFormState();
}

class _SingerIdentityFormState extends State<SingerIdentityForm>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  late final TextEditingController model = TextEditingController(
    text: widget.state.phoneModelNote.value,
  );
  late String selected = widget.state.singerSeat.value;
  late String selectedPart = widget.state.singerPart.value;
  bool saving = false;

  @override
  void dispose() {
    model.dispose();
    super.dispose();
  }

  Future<void> _save(Map<String, String> row) async {
    if (saving) return;
    final seat = selected, part = selectedPart, name = row['name'] ?? '';
    final phoneModel = model.text.trim();
    setState(() => saving = true);
    try {
      await LiveTapController.instance.beginIdentityChange();
    } catch (_) {
      if (mounted) setState(() => saving = false);
      return;
    }
    if (widget.state.singerSeat.value != seat) {
      widget.state.claimedSeat.value = '';
    }
    widget.state.singerSeat.value = seat;
    widget.state.singerName.value = name;
    widget.state.singerPart.value = part;
    widget.state.phoneModelNote.value = phoneModel;
    try {
      await widget.state.savePerformerIdentity();
      await widget.onSave();
      LiveTapController.instance.identitySaved();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Your identity is saved.')),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Could not save or send your identity. Please try again.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ValueListenableBuilder(
      valueListenable: widget.state.singerRoster,
      builder: (context, roster, _) {
        final rows =
            roster.where((row) => (row['name'] ?? '').isNotEmpty).toList();
        // Retain the saved identity even before the controller's roster arrives.
        if (widget.state.singerSeat.value.isNotEmpty &&
            widget.state.singerName.value.isNotEmpty &&
            !rows.any((row) => row['id'] == widget.state.singerSeat.value)) {
          rows.add({
            'id': widget.state.singerSeat.value,
            'name': widget.state.singerName.value,
            'part': widget.state.singerPart.value,
          });
        }
        final selectedRow =
            rows.where((row) => row['id'] == selected).firstOrNull;
        final parts = [
          ..._voiceParts,
          if (selectedPart.isNotEmpty && !_voiceParts.contains(selectedPart))
            selectedPart,
        ];
        final decoration = InputDecoration(
          isDense: true,
          border: OutlineInputBorder(),
          contentPadding: EdgeInsets.symmetric(
            horizontal: 8,
            vertical:
                widget.denseRow
                    ? 0
                    : widget.compactRow
                    ? 4
                    : 8,
          ),
        );
        final fields = <Widget>[
          SizedBox(
            key: const ValueKey('identity-name-save-row'),
            height:
                widget.denseRow
                    ? 48
                    : widget.compactRow
                    ? 64
                    : 96,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    key: ValueKey(
                      'identity-name-$selected-${rows.map((row) => row['id']).join(',')}',
                    ),
                    initialValue: selectedRow == null ? null : selected,
                    isExpanded: true,
                    style: Theme.of(
                      context,
                    ).textTheme.bodyMedium?.copyWith(fontSize: 14),
                    decoration: decoration.copyWith(
                      labelText: 'Your name',
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical:
                            widget.denseRow
                                ? 12
                                : widget.compactRow
                                ? 20
                                : 32,
                      ),
                      constraints: BoxConstraints.tightFor(
                        height:
                            widget.denseRow
                                ? 48
                                : widget.compactRow
                                ? 64
                                : 96,
                      ),
                    ),
                    hint: Text(
                      rows.isEmpty ? 'Waiting…' : 'Select your name',
                      style: const TextStyle(fontSize: 13),
                    ),
                    items:
                        rows
                            .map(
                              (row) => DropdownMenuItem(
                                value: row['id'],
                                child: Text(
                                  row['name']!,
                                  style: TextStyle(
                                    color: choirPartLabelColor(
                                      row['part'] ?? '',
                                    ),
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                    onChanged:
                        saving
                            ? null
                            : (value) async {
                              if (saving) return;
                              final row = rows.where((row) => row['id'] == value).firstOrNull;
                              if (row == null) return;
                              setState(() {
                                selected = value ?? '';
                                selectedPart = row['part'] ?? '';
                              });
                              await _save(row);
                            },
                  ),
                ),
                const SizedBox(width: 6),
                FilledButton(
                  style:
                      widget.compactRow
                          ? FilledButton.styleFrom(
                            minimumSize: Size(0, widget.denseRow ? 24 : 32),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          )
                          : null,
                  onPressed:
                      saving || selectedRow == null
                          ? null
                          : () => _save(selectedRow),
                  child: Text(saving ? 'Saving…' : 'Save'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          DropdownButtonFormField<String>(
            key: ValueKey('identity-part-$selectedPart'),
            initialValue: parts.contains(selectedPart) ? selectedPart : null,
            isExpanded: true,
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(fontSize: 14),
            decoration: decoration.copyWith(labelText: 'Your voice part'),
            hint: const Text(
              'Choose the part you sing today',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13),
            ),
            items:
                parts
                    .map(
                      (part) => DropdownMenuItem(
                        value: part,
                        child: Text(
                          _partLabel(part),
                          style: TextStyle(color: choirPartLabelColor(part)),
                        ),
                      ),
                    )
                    .toList(),
            onChanged:
                saving
                    ? null
                    : (value) => setState(() => selectedPart = value ?? ''),
          ),
          const SizedBox(height: 4),
          TextField(
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(fontSize: 14),
            controller: model,
            enabled: !saving,
            maxLength: 80,
            textInputAction: TextInputAction.done,
            decoration: decoration.copyWith(
              label: Text(
                'Phone model (optional)',
                style:
                    widget.compactRow
                        ? const TextStyle(fontSize: 11, height: 1)
                        : null,
              ),
              hintText: 'For example, iPhone 14 or Pixel 8',
              counterText: '',
            ),
          ),
        ];
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children:
              widget.compactRow
                  ? [
                    fields[0],
                    fields[1],
                    Row(
                      children: [
                        Expanded(flex: 4, child: fields[2]),
                        const SizedBox(width: 6),
                        Expanded(flex: 5, child: fields[4]),
                      ],
                    ),
                  ]
                  : fields,
        );
      },
    );
  }
}

const _voiceParts = <String>[
  'soprano_shadow',
  'alto_shadow',
  'baritone_shadow',
  'soprano_l1',
  'soprano_l2',
  'alto_l1',
  'alto_l2',
  'tenor_l',
  'bass_l',
];

String _partLabel(String value) => value.replaceAll('_', ' ');
