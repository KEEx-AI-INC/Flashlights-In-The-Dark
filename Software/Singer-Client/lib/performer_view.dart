import 'package:flutter/material.dart';
import 'model/client_state.dart';
import 'dart:io';
import 'network/osc_listener.dart';

/// Singer-facing status only. The Mac remains the transport authority.
class PerformerView extends StatelessWidget {
  const PerformerView({
    super.key,
    required this.state,
    required this.onSetup,
    required this.onReconnect,
    required this.onStop,
    this.refreshing = false,
  });
  final ClientState state;
  final VoidCallback onSetup;
  final VoidCallback onReconnect;
  final Future<void> Function() onStop;
  final bool refreshing;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([
      state.connected,
      state.myIndex,
      state.runtimePackage,
      state.preparation,
      state.stopped,
      state.testMode,
      state.flashOn,
      state.audioPlaying,
      state.cueRoutingIssue,
      state.singerName,
      state.singerSeat,
      state.singerRoster,
      state.claimedSeat,
    ]),
    builder: (context, _) {
      final connected = state.connected.value;
      final stopped = state.stopped.value;
      final testing = state.testMode.value;
      final preparation = state.preparation.value;
      final seat = state.seatForSlot(state.myIndex.value);
      final reserve = seat?.label.startsWith('Reserve') ?? false;
      final active = state.flashOn.value || state.audioPlaying.value;
      final issue = state.cueRoutingIssue.value ?? preparation.issue;
      final ready = preparation.status == 'ready' && issue == null;
      final title =
          stopped
              ? 'Stopped safely'
              : !connected
              ? 'Finding the conductor'
              : reserve
              ? 'Reserve phone'
              : testing
              ? 'Phone check'
              : issue != null
              ? 'Needs attention'
              : active
              ? 'Following the music'
              : ready
              ? 'Ready for your cue'
              : 'Connected · standing by';
      final detail =
          stopped
              ? 'Your phone will stay quiet until the conductor starts a fresh session.'
              : !connected
              ? 'Join the same rehearsal Wi-Fi as the Mac and keep this app open. Guest networks may prevent connection.'
              : reserve
              ? 'You are on standby. Wait for the conductor to activate your assignment.'
              : testing
              ? 'The conductor is checking this phone. This is a test, not the performance.'
              : issue != null
              ? 'Please ask the conductor to check this phone before continuing.'
              : active
              ? 'Sound and light are being controlled from the Mac.'
              : ready
              ? 'No need to press Play. Keep this screen open and follow your conductor.'
              : 'The Mac is connected. Waiting for the conductor to prepare your sound and light.';
      final accent =
          stopped || issue != null
              ? const Color(0xFFFFC477)
              : connected
              ? const Color(0xFF83E0C1)
              : const Color(0xFFCBB9FF);
      return Scaffold(
        backgroundColor: const Color(0xFF10131C),
        appBar: AppBar(
          backgroundColor: const Color(0xFF10131C),
          title: const Text(
            'Flashlights',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          actions: [
            IconButton(
              tooltip: 'Help & setup',
              onPressed: onSetup,
              icon: const Icon(Icons.tune_rounded),
            ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 28),
                children: [
                  Text(
                    'IN THE DARK',
                    style: TextStyle(
                      letterSpacing: 3,
                      color: accent,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    key: ValueKey('main-singer-${state.singerSeat.value}'),
                    initialValue:
                        state.singerRoster.value.any(
                              (r) => r['id'] == state.singerSeat.value,
                            )
                            ? state.singerSeat.value
                            : null,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: 'Your name',
                      hintText:
                          state.singerRoster.value.isEmpty
                              ? 'Connect to the conductor for names'
                              : 'Select your name',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(28),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 16,
                      ),
                    ),
                    items:
                        state.singerRoster.value
                            .map(
                              (row) => DropdownMenuItem(
                                value: row['id'],
                                child: Text(
                                  [
                                    row['name'] ?? '',
                                    if ((row['choirVoicePart'] ?? '')
                                        .isNotEmpty)
                                      row['choirVoicePart']!,
                                  ].join(' · '),
                                ),
                              ),
                            )
                            .toList(),
                    onChanged: (value) async {
                      if (value == null) return;
                      final row = state.singerRoster.value.firstWhere(
                        (r) => r['id'] == value,
                      );
                      final practicePart = state.practicePartForIdentity(row);
                      state.singerSeat.value = value;
                      state.singerName.value = row['name'] ?? '';
                      state.singerPart.value = practicePart;
                      state.claimedSeat.value = '';
                      try {
                        await state.savePerformerIdentity();
                        await OscListener.instance.announcePresence();
                      } catch (_) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Could not save or send your name. Please try again.',
                              ),
                            ),
                          );
                        }
                      }
                    },
                  ),
                  const SizedBox(height: 28),
                  Semantics(
                    liveRegion: true,
                    child: Row(
                      children: [
                        Icon(
                          connected
                              ? Icons.link_rounded
                              : Icons.wifi_find_rounded,
                          color: accent,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            connected
                                ? 'Connected to conductor'
                                : 'Not connected yet',
                            style: TextStyle(color: accent, fontSize: 16),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),
                  Container(
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1C2230),
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: accent.withValues(alpha: 0.3)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          stopped
                              ? Icons.pause_circle_outline
                              : testing
                              ? Icons.science_outlined
                              : reserve
                              ? Icons.hourglass_empty
                              : Icons.auto_awesome_outlined,
                          size: 38,
                          color: accent,
                        ),
                        const SizedBox(height: 20),
                        Text(
                          title,
                          style: const TextStyle(
                            fontSize: 30,
                            height: 1.15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Text(
                          detail,
                          style: const TextStyle(
                            fontSize: 17,
                            height: 1.5,
                            color: Color(0xFFD0D6E3),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 24),
                  const Text(
                    'YOUR PHONE',
                    style: TextStyle(
                      fontSize: 12,
                      letterSpacing: 1.6,
                      color: Color(0xFF9FAABE),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    state.singerName.value.isEmpty
                        ? (seat?.label ?? 'Awaiting assignment')
                        : state.singerName.value,
                    style: const TextStyle(
                      fontSize: 21,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    state.singerName.value.isEmpty
                        ? 'Confirm this role with the conductor.'
                        : state.claimedSeat.value.isEmpty
                        ? 'Seat claim pending · ask the conductor.'
                        : state.claimedSeat.value != state.singerSeat.value
                        ? 'Assigned nearby (${state.claimedSeat.value}) · confirm your position. Musical route unchanged.'
                        : 'Seat ${state.claimedSeat.value} claimed · musical routing needs conductor approval.',
                    style: TextStyle(color: Color(0xFF9FAABE)),
                  ),
                  const SizedBox(height: 24),
                  Wrap(
                    spacing: 12,
                    runSpacing: 12,
                    children: [
                      _OutputBadge(
                        icon: Icons.volume_up_outlined,
                        label: 'Sound',
                        active: state.audioPlaying.value,
                      ),
                      _OutputBadge(
                        icon: Icons.flashlight_on_outlined,
                        label: 'Light',
                        active: state.flashOn.value,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Status reported by this phone.',
                    style: TextStyle(fontSize: 12, color: Color(0xFF9FAABE)),
                  ),
                  const SizedBox(height: 28),
                  if (!connected) ...[
                    FilledButton.icon(
                      onPressed: refreshing ? null : onReconnect,
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(52),
                      ),
                      icon: const Icon(Icons.refresh),
                      label: Text(
                        refreshing ? 'Reconnecting…' : 'Try connection again',
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  OutlinedButton.icon(
                    onPressed: () async {
                      try {
                        await onStop();
                      } catch (_) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Could not confirm all outputs stopped. Ask the conductor for help.',
                              ),
                            ),
                          );
                        }
                      }
                    },
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                      foregroundColor: const Color(0xFFFFC477),
                    ),
                    icon: const Icon(Icons.stop_circle_outlined),
                    label: const Text('Stop this phone'),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Keep the app open. Use your phone’s volume buttons for a comfortable level.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: Color(0xFF9FAABE),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _OutputBadge extends StatelessWidget {
  const _OutputBadge({
    required this.icon,
    required this.label,
    required this.active,
  });
  final IconData icon;
  final String label;
  final bool active;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    decoration: BoxDecoration(
      color: active ? const Color(0xFF24463F) : const Color(0xFF1C2230),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          icon,
          color: active ? const Color(0xFF83E0C1) : const Color(0xFF9FAABE),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Text(
            '$label · ${active ? 'Active' : 'Quiet'}',
            style: const TextStyle(fontSize: 16),
          ),
        ),
      ],
    ),
  );
}

class SingerIdentitySheet extends StatefulWidget {
  const SingerIdentitySheet({
    super.key,
    required this.state,
    required this.onSave,
  });
  final ClientState state;
  final Future<void> Function() onSave;
  @override
  State<SingerIdentitySheet> createState() => _SingerIdentitySheetState();
}

class _SingerIdentitySheetState extends State<SingerIdentitySheet> {
  late final TextEditingController model = TextEditingController(
    text: widget.state.phoneModelNote.value,
  );
  String? selected;
  String selectedPart = '';
  @override
  void initState() {
    super.initState();
    selected = widget.state.singerSeat.value;
    selectedPart = widget.state.singerPart.value;
  }

  @override
  void dispose() {
    model.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        24,
        24,
        MediaQuery.viewInsetsOf(context).bottom + 24,
      ),
      child: SingleChildScrollView(
        child: ValueListenableBuilder(
          valueListenable: widget.state.singerRoster,
          builder:
              (context, rows, _) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Your rehearsal identity',
                    style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<String>(
                    key: ValueKey('voice-part-$selectedPart'),
                    initialValue:
                        rows.any((r) => r['id'] == selected) ? selected : null,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Your name'),
                    items:
                        rows
                            .where((r) => (r['name'] ?? '').isNotEmpty)
                            .map(
                              (r) => DropdownMenuItem(
                                value: r['id'],
                                child: Text(
                                  [
                                    r['name']!,
                                    if ((r['choirVoicePart'] ?? '').isNotEmpty)
                                      r['choirVoicePart']!,
                                  ].join(' · '),
                                ),
                              ),
                            )
                            .toList(),
                    onChanged:
                        (value) => setState(() {
                          selected = value;
                          final row =
                              rows.where((r) => r['id'] == value).firstOrNull;
                          if (row != null) {
                            selectedPart = widget.state.practicePartForIdentity(
                              row,
                            );
                          }
                        }),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue:
                        _voiceParts.contains(selectedPart)
                            ? selectedPart
                            : null,
                    decoration: const InputDecoration(
                      labelText: 'Practice part',
                    ),
                    items:
                        _voiceParts
                            .map(
                              (part) => DropdownMenuItem(
                                value: part,
                                child: Text(_partLabel(part)),
                              ),
                            )
                            .toList(),
                    onChanged:
                        (value) => setState(() => selectedPart = value ?? ''),
                  ),
                  const Text(
                    'Choose the part you sing today. The conductor can review the seat and route separately.',
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Detected platform: ${Platform.isIOS
                        ? 'iOS'
                        : Platform.isAndroid
                        ? 'Android'
                        : 'Other'}',
                  ),
                  TextField(
                    controller: model,
                    maxLength: 80,
                    decoration: const InputDecoration(
                      labelText: 'Phone model (optional)',
                      hintText: 'For example, iPhone 14 or Pixel 8',
                    ),
                  ),
                  const Text(
                    'Your choice and phone description are shared with the rehearsal Mac. This does not change the musical route.',
                  ),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed:
                        rows.any((r) => r['id'] == selected)
                            ? () async {
                              final row = rows.firstWhere(
                                (r) => r['id'] == selected,
                              );
                              widget.state.singerSeat.value = row['id']!;
                              widget.state.singerName.value = row['name']!;
                              widget.state.singerPart.value = selectedPart;
                              widget.state.phoneModelNote.value =
                                  model.text.trim();
                              try {
                                await widget.state.savePerformerIdentity();
                                await widget.onSave();
                                if (context.mounted) Navigator.pop(context);
                              } catch (_) {
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text(
                                        'Could not send identity. Please retry.',
                                      ),
                                    ),
                                  );
                                }
                              }
                            }
                            : null,
                    child: const Text('Use this identity'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Cancel'),
                  ),
                ],
              ),
        ),
      ),
    ),
  );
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
