import 'discovery_retry.dart';
import '../live_tap.dart';
import '../model/performance_monitor.dart';
// Copyright © 2025.  MIT-licensed.

import '../local_preview.dart';
import '../spatial_light_plan.dart';
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';

import 'package:audio_session/audio_session.dart' as audio_session;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:torch_light/torch_light.dart';

import '../model/client_state.dart';
import '../model/event_recipe.dart';
import '../model/runtime_package.dart';
import '../native_audio.dart';
import '../services/mic_input.dart';
import 'osc_messages.dart';
import 'osc_packet.dart';
import 'cue_scheduler.dart';

const MethodChannel _torchChannel = MethodChannel('ai.keex.flashlights/torch');
const bool kEnableMic = false;
const int _oscPort = 9000;
const Duration _fastHelloInterval = Duration(seconds: 2);
const Duration _slowHelloInterval = Duration(seconds: 2);
const Duration _conductorTimeout = Duration(seconds: 8);
const Duration _watchdogTick = Duration(seconds: 1);
const int _legacySoundEventCount = 32;
const bool kPrimerPlaybackEnabled = true;
const Duration _lightSequenceTick = Duration(milliseconds: 16);

enum _EventTriggerComponentMode { all, audioOnly, lightingOnly }

_EventTriggerComponentMode _componentModeFromPayload(List<Object> payload) {
  for (final value in payload.skip(1)) {
    if (value is! String) {
      continue;
    }
    switch (value.trim().toLowerCase()) {
      case 'audio_only':
        return _EventTriggerComponentMode.audioOnly;
      case 'lighting_only':
        return _EventTriggerComponentMode.lightingOnly;
      case 'all':
        return _EventTriggerComponentMode.all;
    }
  }
  return _EventTriggerComponentMode.all;
}

@visibleForTesting
Duration playbackDelayForStartAtMs(double? startAtMs, {DateTime? now}) {
  if (startAtMs == null) {
    return Duration.zero;
  }
  final reference = now ?? DateTime.now();
  final alignedNowMs =
      reference.millisecondsSinceEpoch + client.clockOffsetMs.value;
  final delayMs = (startAtMs - alignedNowMs).clamp(0, double.infinity).toInt();
  return Duration(milliseconds: delayMs);
}

@visibleForTesting
bool cueTimestampIsFresh(
  double sentAtMs, {
  double? startAtMs,
  DateTime? now,
  double? conductorMinusClientMs,
}) {
  final local = (now ?? DateTime.now()).millisecondsSinceEpoch.toDouble();
  final conductorNow =
      local + (conductorMinusClientMs ?? client.clockOffsetMs.value);
  if (!sentAtMs.isFinite || (startAtMs != null && !startAtMs.isFinite)) {
    return false;
  }
  final target = startAtMs ?? sentAtMs;
  return conductorNow - target <= 250 &&
      target - conductorNow <= 10000 &&
      conductorNow - sentAtMs <= 10000;
}

@visibleForTesting
double interpolateLightLevel(
  List<LightingKeyframe> keyframes,
  double elapsedMs,
) {
  if (keyframes.isEmpty) {
    return 0.0;
  }

  final clampedElapsed = elapsedMs.clamp(0.0, double.infinity);
  if (clampedElapsed <= keyframes.first.atMs) {
    return keyframes.first.level;
  }
  for (var index = 1; index < keyframes.length; index += 1) {
    final previous = keyframes[index - 1];
    final current = keyframes[index];
    if (clampedElapsed < current.atMs) {
      if (previous.interpolation == 'step') {
        return previous.level;
      }
      final span = current.atMs - previous.atMs;
      if (span <= 0) {
        return current.level;
      }
      final t = (clampedElapsed - previous.atMs) / span;
      return previous.level + (current.level - previous.level) * t;
    }
  }
  return keyframes.last.level;
}

String? _normaliseAudioPlayToken(String raw) {
  var value = raw.trim();
  if (value.isEmpty) {
    return null;
  }
  if (value.startsWith('./')) {
    value = value.substring(2);
  }
  if (value.contains('/')) {
    value = value.split('/').last;
  }
  return value;
}

@visibleForTesting
String? resolvePrimerAudioPlayFile(String raw) {
  final token = _normaliseAudioPlayToken(raw);
  if (token == null || token.isEmpty) {
    return null;
  }

  final lower = token.toLowerCase();
  if (lower.startsWith('short') || lower.startsWith('long')) {
    return token;
  }

  final legacyPrimer = RegExp(r'^a(\d+)(?:\.mp3)?$', caseSensitive: false);
  final match = legacyPrimer.firstMatch(token);
  if (match == null) {
    return null;
  }

  final value = int.tryParse(match.group(1) ?? '');
  if (value == null) {
    return null;
  }
  if (value >= 0 && value <= 48) {
    return 'Short$value.mp3';
  }
  if (value >= 50 && value <= 98) {
    return 'Long$value.mp3';
  }
  return null;
}

@visibleForTesting
String? resolveBundledAudioPlayAssetKey(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return null;
  }

  var value = trimmed;
  if (value.startsWith('./')) {
    value = value.substring(2);
  }

  if (value.startsWith('available-sounds/')) {
    if (!value.toLowerCase().endsWith('.mp3')) {
      value = '$value.mp3';
    }
    return value;
  }

  final token = _normaliseAudioPlayToken(value);
  if (token == null || token.isEmpty) {
    return null;
  }

  String? prefixedAsset(String folder, String stem, int number) {
    if (number < 1 || number > _legacySoundEventCount) {
      return null;
    }
    return 'available-sounds/$folder/$stem$number.mp3';
  }

  final directBank = RegExp(r'^([bcd])(\d+)(?:\.mp3)?$', caseSensitive: false);
  final directMatch = directBank.firstMatch(token);
  if (directMatch != null) {
    final stem = directMatch.group(1)!.toLowerCase();
    final number = int.tryParse(directMatch.group(2) ?? '');
    if (number == null) {
      return null;
    }
    switch (stem) {
      case 'b':
        return prefixedAsset('sound-events-LEFT', 'b', number);
      case 'c':
        return prefixedAsset('sound-events-CENTER', 'c', number);
      case 'd':
        return prefixedAsset('sound-events-RIGHT', 'd', number);
    }
  }

  final familyBank = RegExp(
    r'^(se[clr])-(\d+)(?:\.mp3)?$',
    caseSensitive: false,
  );
  final familyMatch = familyBank.firstMatch(token);
  if (familyMatch == null) {
    return null;
  }

  final family = familyMatch.group(1)!.toLowerCase();
  final zeroBasedIndex = int.tryParse(familyMatch.group(2) ?? '');
  if (zeroBasedIndex == null) {
    return null;
  }

  // The repo currently ships 32 legacy left/center/right sound-event MP3s
  // per family. Map the 0-based transport vocabulary onto those bundled files.
  final assetNumber = zeroBasedIndex + 1;
  switch (family) {
    case 'sel':
      return prefixedAsset('sound-events-LEFT', 'b', assetNumber);
    case 'sec':
      return prefixedAsset('sound-events-CENTER', 'c', assetNumber);
    case 'ser':
      return prefixedAsset('sound-events-RIGHT', 'd', assetNumber);
    default:
      return null;
  }
}

class _NetworkEvent {
  const _NetworkEvent({
    required this.timestamp,
    required this.category,
    required this.message,
    this.data,
  });

  final DateTime timestamp;
  final String category;
  final String message;
  final Map<String, Object?>? data;

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'timestamp': timestamp.toIso8601String(),
      'category': category,
      'message': message,
      if (data != null) 'data': data,
    };
  }
}

class _InboundDatagram {
  const _InboundDatagram({
    required this.message,
    required this.address,
    required this.port,
  });

  final OSCMessage message;
  final InternetAddress address;
  final int port;
}

class _CueEnvelope {
  const _CueEnvelope({
    required this.slot,
    required this.protocolVersion,
    required this.showSessionId,
    required this.seq,
    required this.cueId,
    required this.sentAtMs,
    required this.payload,
  });

  final int slot;
  final int protocolVersion;
  final String showSessionId;
  final int seq;
  final String cueId;
  final int sentAtMs;
  final List<Object> payload;

  static _CueEnvelope? fromOsc(OSCMessage message) {
    final args = message.arguments;
    if (args.length < 6) return null;

    final slot = args[0];
    final protocolVersion = args[1];
    final showSessionId = args[2];
    final seq = args[3];
    final cueId = args[4];
    final sentAtMs = args[5];

    if (slot is! int ||
        protocolVersion is! int ||
        showSessionId is! String ||
        seq is! int ||
        cueId is! String ||
        sentAtMs is! int) {
      return null;
    }

    return _CueEnvelope(
      slot: slot,
      protocolVersion: protocolVersion,
      showSessionId: showSessionId,
      seq: seq,
      cueId: cueId,
      sentAtMs: sentAtMs,
      payload: args.length > 6 ? args.sublist(6) : const <Object>[],
    );
  }
}

Future<RawDatagramSocket> _bindReceiveSocket({int port = _oscPort, bool localOnly = false}) {
  return RawDatagramSocket.bind(
    localOnly ? InternetAddress.loopbackIPv4 : InternetAddress.anyIPv4,
    port,
    reuseAddress: true,
    reusePort: true,
  );
}

class OscListener {
  OscListener._() : _testBeatAudioSupported = false, _testDiscoveryPort = null, _beforeDiscoveryCleanup = null;
  static final OscListener instance = OscListener._();

  @visibleForTesting
  OscListener.forTesting({bool beatAudioSupported = false, int? localDiscoveryPort, Future<void> Function()? beforeDiscoveryCleanup})
    : _testBeatAudioSupported = beatAudioSupported, _testDiscoveryPort = localDiscoveryPort, _beforeDiscoveryCleanup = beforeDiscoveryCleanup;
  final Future<void> Function()? _beforeDiscoveryCleanup;
  final int? _testDiscoveryPort;
  @visibleForTesting
  int? get discoveryPortForTesting => _recvSocket?.port;
  final bool _testBeatAudioSupported;

  OSCSocket? _socket;
  RawDatagramSocket? _recvSocket;
  StreamSubscription<RawSocketEvent>? _recvSubscription;
  StreamSubscription<List<int>>? _micSubscription;

  final MicInput _mic = MicInputStub();
  bool _running = false;

  Timer? _helloTimer;
  Duration _currentHelloInterval = _fastHelloInterval;
  Timer? _disconnectTimer;
  Timer? _conductorWatchdog;
  Timer? _outputStatusTimer;
  int _outputReportSequence = 0;
  String _nativeBeatCapability = "";

  Future<void> _requireBeatAudioSupport() async {
    if (Platform.isIOS || _testBeatAudioSupported) return;
    final output = await NativeAudio.outputDiagnostics();
    if (!Platform.isAndroid ||
        output?["beatTransportCapability"] != "android-native-monotonic-1") {
      throw StateError("Install a client with native rehearsal audio support");
    }
  }

  double _reportedTorchLevel = 0;
  String _reportedTorchStatus = 'unknown';

  late final DiscoveryRetry _discovery = DiscoveryRetry(_rebindSockets);
  ValueListenable<String> get discoveryHealth => _discovery.health;
  bool get discoveryListening => _running && _recvSocket != null && !_discovery.active;
  int _listenerGeneration = 0;
  Future<void>? _starting;
  Future<void>? _stopping;

  Future<void> _dispatchQueue = Future<void>.value();
  final CueScheduler _scheduler = CueScheduler();
  int _prepareGeneration = 0;
  String _lastOutputStopReason = '';
  int _outputStopsPending = 0;
  int _transportEpoch = 0;
  final Map<String, String> _ackStatuses = <String, String>{};
  @visibleForTesting
  final List<List<Object>> testAcknowledgements = <List<Object>>[];
  int _playbackToken = 0;
  int _lightSequenceToken = 0;
  int _torchCommandToken = 0;
  final Map<String, Timer> _primerDedupTimers = <String, Timer>{};
  Timer? _lightSequenceTimer;
  Timer? _audioResetTimer;
  static const Duration _primerDedupHold = Duration(seconds: 5);
  double _lastAppliedLightLevel = -1.0;
  String? _activeLightingSummary;
  String? _activeLightingPart;
  int? _activeLightingEventId;
  double? _lastCueReceivedAtMs;
  double? _lastRequestedCueStartAtMs;
  int? _lastScheduledAudioDelayMs;
  int _clockStableSamples = 0;
  double? _lastSyncRttMs;
  String? _lastSyncMode;
  double? _lastSyncCalibratedAtMs;
  Map<String, Object?>? _lastNativeAudioSchedule;

  final List<_NetworkEvent> _eventLog = <_NetworkEvent>[];
  static const int _maxLogEntries = 600;
  // Separate bounded failure history survives routine hello/sync log eviction.
  final List<Map<String, Object?>> _transportFailures = [];

  InternetAddress? _trustedConductorAddress;
  int? _trustedConductorPort;
  String? _lockedShowSessionId;
  final LinkedHashSet<String> _retiredSessions = LinkedHashSet<String>();
  DateTime? _lastConductorHeartbeat;

  int _unknownSenderCount = 0;
  int _protocolMismatchCount = 0;
  int _duplicatesDropped = 0;
  int _outOfOrderDropped = 0;
  int _slotMismatchCount = 0;

  int _lastProcessedSeq = -1;
  String? _lastAcceptedCueAddress;
  String? _lastAcceptedCueId;
  final LinkedHashMap<String, DateTime> _recentCueIds =
      LinkedHashMap<String, DateTime>();
  static const Duration _cueIdTtl = Duration(minutes: 3);
  static const int _maxCueIdCacheSize = 4096;

  void _record(String category, String message, [Map<String, Object?>? data]) {
    final event = _NetworkEvent(
      timestamp: DateTime.now().toUtc(),
      category: category,
      message: message,
      data: data == null ? null : Map<String, Object?>.unmodifiable(data),
    );
    _eventLog.add(event);
    if (_eventLog.length > _maxLogEntries) {
      _eventLog.removeRange(0, _eventLog.length - _maxLogEntries);
    }

    if (kDebugMode) {
      final suffix = data == null ? '' : ' $data';
      debugPrint('[OSC][$category] $message$suffix');
    }
  }

  void _resetCueOrderingState() {
    _lastProcessedSeq = -1;
    _recentCueIds.clear();
    _ackStatuses.clear();
  }

  void _setCueRoutingIssue(String? issue) {
    if (client.cueRoutingIssue.value == issue) {
      return;
    }
    client.cueRoutingIssue.value = issue;
  }

  void _updateClockOffsetFromSync(OSCMessage message) {
    if (_lastSyncMode == 'rtt') return;
    if (message.arguments.isEmpty) {
      return;
    }

    final raw = message.arguments.first;
    double? remoteMs;
    if (raw is int) {
      remoteMs = raw.toDouble();
    } else if (raw is double) {
      remoteMs = raw;
    } else if (raw is BigInt) {
      remoteMs = raw.toDouble();
    }
    if (remoteMs == null) {
      return;
    }

    final localNowMs = DateTime.now().millisecondsSinceEpoch.toDouble();
    final measuredOffsetMs = remoteMs - localNowMs;
    final current = client.clockOffsetMs.value;
    final nextOffsetMs = current == 0
        ? measuredOffsetMs
        : (measuredOffsetMs - current).abs() > 250
        ? measuredOffsetMs
        : current + ((measuredOffsetMs - current) * 0.2);

    client.clockOffsetMs.value = nextOffsetMs;
    _lastSyncMode = 'broadcast';
    _lastSyncCalibratedAtMs = localNowMs;
    _record('sync', 'Updated clock offset', <String, Object?>{
      'remoteMs': remoteMs.round(),
      'offsetMs': nextOffsetMs.round(),
      'measuredOffsetMs': measuredOffsetMs.round(),
    });
  }

  void _applyClockCalibration({
    required double offsetMs,
    required double rttMs,
    required String mode,
    String? requestId,
  }) {
    if (!offsetMs.isFinite || !rttMs.isFinite || rttMs < 0 || rttMs > 100) {
      return;
    }
    final current = client.clockOffsetMs.value;
    final delta = offsetMs - current;
    final active = _beatRun?['started'] == true;
    if (_clockStableSamples > 0 && delta.abs() > 50) {
      _clockStableSamples = 0;
      if (active) {
        // A new clock estimate does not rewrite native schedules already playing.
        _record('sync', 'Recalibrating while existing audio continues');
      }
    }
    // Only a stopped phone may establish a new offset. Small running updates
    // slew the estimate; native starts already scheduled remain monotonic.
    client.clockOffsetMs.value = _clockStableSamples == 0
        ? offsetMs
        : current + delta.clamp(-2.0, 2.0);
    _clockStableSamples++;
    _lastSyncRttMs = rttMs;
    _lastSyncMode = mode;
    _lastSyncCalibratedAtMs = DateTime.now().millisecondsSinceEpoch.toDouble();
    final nextOffsetMs = client.clockOffsetMs.value;
    _record('sync', 'Applied sync calibration', <String, Object?>{
      if (requestId != null) 'requestId': requestId,
      'offsetMs': nextOffsetMs.round(),
      'rttMs': rttMs.round(),
      'mode': mode,
    });
  }

  bool _handleStructuredSync(OSCMessage message) {
    final args = message.arguments;
    if (args.length < 3 || args.first is! String) {
      return false;
    }
    final mode = (args.first as String).trim().toLowerCase();
    switch (mode) {
      case 'request':
        final requestId = args[1];
        final conductorSentAt = args[2];
        if (requestId is! String || conductorSentAt is! int) {
          return false;
        }
        final receivedAtMs = DateTime.now().millisecondsSinceEpoch;
        _sendSyncReply(
          requestId: requestId,
          conductorSentAtMs: conductorSentAt,
          clientReceivedAtMs: receivedAtMs,
        );
        return true;
      case 'calibration':
        if (args.length < 5) {
          return false;
        }
        final requestId = args[1];
        final offset = args[2];
        final rtt = args[3];
        if (requestId is! String || offset is! int || rtt is! int) {
          return false;
        }
        _applyClockCalibration(
          offsetMs: offset.toDouble(),
          rttMs: rtt.toDouble(),
          mode: 'rtt',
          requestId: requestId,
        );
        return true;
      default:
        return false;
    }
  }

  void _sendSyncReply({
    required String requestId,
    required int conductorSentAtMs,
    required int clientReceivedAtMs,
  }) {
    final conductor = _trustedConductorAddress;
    final conductorPort = _trustedConductorPort;
    if (conductor == null || conductorPort == null) {
      return;
    }
    final clientSentAtMs = DateTime.now().millisecondsSinceEpoch;
    final msg = OSCMessage(
      '/sync',
      arguments: <Object>[
        'reply',
        client.myIndex.value,
        requestId,
        conductorSentAtMs,
        clientReceivedAtMs,
        clientSentAtMs,
        client.deviceId.value,
      ],
    );
    _sendBestEffort(
      msg,
      destination: conductor,
      port: conductorPort,
      category: 'sync',
    );
    _record('sync', 'Sent sync reply', <String, Object?>{
      'requestId': requestId,
      'slot': client.myIndex.value,
    });
  }

  bool get _performanceContinues => _beatRun?['started'] == true ||
      (LiveTapController.instance.ownsOutput && LiveTapController.instance.monitorVisible &&
       !LiveTapController.instance.monitorStopped);

  void _unlockConductor({required String reason}) {
    if (_performanceContinues &&
        (reason == 'watchdog timeout' || reason == 'conductor heartbeat timeout')) {
      // Keep the admitted session/identity. Discovery retries must not replace
      // a running performance or erase an explicit Stop.
      client.connected.value = false;
      _clockStableSamples = 0;
      _lastSyncCalibratedAtMs = null;
      if (_running) _restartHelloTimer(_fastHelloInterval);
      return;
    }
    if (_trustedConductorAddress != null) {
      // Link loss cancels local work, but does not erase an explicit STOP.
      unawaited(stopOutputs(reason: reason));
    }
    final hadLock = _trustedConductorAddress != null;
    _trustedConductorAddress = null;
    _trustedConductorPort = null;
    _lockedShowSessionId = null;
    _clockStableSamples = 0;
    _lastSyncCalibratedAtMs = null;
    _lastConductorHeartbeat = null;

    if (hadLock) {
      _record('pairing', 'Unlocked conductor', <String, Object?>{
        'reason': reason,
      });
    }

    _setCueRoutingIssue(null);
    client.connected.value = false;
    if (_running) {
      _restartHelloTimer(_fastHelloInterval);
    }
  }

  void _lockConductor(InternetAddress address, int port, String showSessionId) {
    if (_lockedShowSessionId != showSessionId) {
      // Keep the packaged rehearsal roster usable if a Mac is restarted or has
      // not yet sent its private roster revision.
      // Preserve the last controller roster across reconnects.
      unawaited(LocalPreviewController.instance.invalidateControllerRoute());
      client.claimedSeat.value = '';
      _assignmentAck = '';
      _assignmentGeneration++;
      _assignmentStatus = 'Waiting for controller assignment';
    }
    if (_scheduler.sessionId != showSessionId) {
      _resetCueOrderingState();
      _clockStableSamples = 0;
      final previous = _scheduler.sessionId;
      if (previous != null) {
        _retiredSessions.add(previous);
        if (_retiredSessions.length > 64) {
          _retiredSessions.remove(_retiredSessions.first);
        }
      }
      unawaited(stopOutputs(reason: 'new session'));
      _scheduler.enterSession(showSessionId);
      _transportEpoch = 0;
      client.stopped.value = _scheduler.stopped;
      client.clockOffsetMs.value = 0;
      _lastSyncCalibratedAtMs = null;
      client.preparation.value = const PreparationState(
        issue: 'Prepare a section on the Mac.',
      );
    }
    _trustedConductorAddress = address;
    _trustedConductorPort = port;
    _lockedShowSessionId = showSessionId;
    _setCueRoutingIssue(null);
    _record('pairing', 'Locked conductor endpoint', <String, Object?>{
      'ip': address.address,
      'port': port,
      'showSessionId': showSessionId,
    });
    _markConductorHeartbeat();
  }

  bool _isTrustedSender(_InboundDatagram datagram) {
    final trustedAddress = _trustedConductorAddress;
    final trustedPort = _trustedConductorPort;
    if (trustedAddress == null || trustedPort == null) return false;
    return datagram.address.address == trustedAddress.address &&
        datagram.port == trustedPort;
  }

  bool _recordUnknownSender(_InboundDatagram datagram, String reason) {
    _unknownSenderCount += 1;
    _record(
      'security',
      'Dropped message from untrusted sender',
      <String, Object?>{
        'reason': reason,
        'ip': datagram.address.address,
        'port': datagram.port,
        'address': datagram.message.address,
      },
    );
    return false;
  }

  void _markConductorHeartbeat() {
    _lastConductorHeartbeat = DateTime.now().toUtc();
    if (!client.connected.value) {
      client.connected.value = true;
      _record('connectivity', 'Connected to trusted conductor');
    }
    _disconnectTimer?.cancel();
    _disconnectTimer = Timer(_conductorTimeout, () {
      _unlockConductor(reason: 'conductor heartbeat timeout');
    });

    if (_currentHelloInterval != _slowHelloInterval) {
      _restartHelloTimer(_slowHelloInterval);
    }
  }

  void _startConductorWatchdog() {
    _outputStatusTimer?.cancel();
    _outputStatusTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!_running ||
          _trustedConductorAddress == null ||
          _lockedShowSessionId == null) {
        return;
      }
      _sendBestEffort(
        OSCMessage(
          '/output/status',
          arguments: <Object>[
            client.myIndex.value,
            client.deviceId.value,
            _lockedShowSessionId!,
            1,
            ++_outputReportSequence,
            _reportedTorchLevel,
            _reportedTorchStatus,
            client.audioPlaying.value ? 1 : 0,
            _scheduler.stopped ? 1 : 0,
            _transportEpoch,
          ],
        ),
        destination: _trustedConductorAddress,
        port: _trustedConductorPort ?? _oscPort,
        category: 'output-status',
      );
    });
    _conductorWatchdog?.cancel();
    _conductorWatchdog = Timer.periodic(_watchdogTick, (_) {
      unawaited(refreshPreparationDiagnostics(loadPackage: false));
      if (_beatRun?['started'] == true &&
          (_lastSyncCalibratedAtMs == null ||
              DateTime.now().millisecondsSinceEpoch - _lastSyncCalibratedAtMs! >
                  8000)) {
        _clockStableSamples = 0;
        // Already scheduled native sound continues; new cues still require
        // fresh calibration and the same admitted session.

      }
      final last = _lastConductorHeartbeat;
      if (last == null) return;
      if (DateTime.now().toUtc().difference(last) > _conductorTimeout) {
        _unlockConductor(reason: 'watchdog timeout');
      }
    });
  }

  Future<void> _rebindSockets(bool Function() current) async {
    await _recvSubscription?.cancel();
    _recvSubscription = null;
    _socket?.close();
    _socket = null;
    _recvSocket?.close();
    _recvSocket = null;

    if (!current() || !_running) return;
    final outgoing = OSCSocket(serverAddress: InternetAddress.anyIPv4,
      serverPort: 0, destination: _testDiscoveryPort == null ? InternetAddress('255.255.255.255') : InternetAddress.loopbackIPv4, destinationPort: _testDiscoveryPort == null ? _oscPort : 9);
    RawDatagramSocket? incoming;
    try {
      await outgoing.bind();
      outgoing.rawSocket?.broadcastEnabled = true;
      incoming = await _bindReceiveSocket(port: _testDiscoveryPort ?? _oscPort, localOnly: _testDiscoveryPort != null);
    } catch (_) {
      await outgoing.close(); incoming?.close(); rethrow;
    }
    if (!current() || !_running) { await outgoing.close(); incoming.close(); return; }
    _socket = outgoing;
    final recv = incoming;
    recv.broadcastEnabled = true;
    _recvSubscription = recv.listen(
      (event) {
        if (event == RawSocketEvent.read) {
          if (!current() || !_running) return;
          final dg = recv.receive();
          if (dg == null) return;
          final parsed = _parseMessage(dg.data);
          if (parsed == null) return;
          _discovery.received();
          _enqueueDispatch(
            _InboundDatagram(
              message: parsed,
              address: dg.address,
              port: dg.port,
            ),
            current: current,
          );
          return;
        }

        if (!current() || !_running) return;
        if (event == RawSocketEvent.closed ||
            event == RawSocketEvent.readClosed) {
          _record('socket', 'Receive socket closed', <String, Object?>{
            'event': '$event',
          });
          unawaited(_scheduleRebind(reason: 'recv socket closed'));
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!current() || !_running) return;
        _record('socket', 'Receive socket error', <String, Object?>{
          'error': error.toString(),
        });
        unawaited(_scheduleRebind(reason: 'recv socket error'));
      },
      onDone: () {
        if (!current() || !_running) return;
        _record('socket', 'Receive socket done');
        unawaited(_scheduleRebind(reason: 'recv socket done'));
      },
    );
    _recvSocket = recv;
  }

  Future<void> _scheduleRebind({required String reason}) async {
    if (!_running) return;
    final generation = _listenerGeneration;
    await _discovery.recover();
    if (_running && generation == _listenerGeneration) _sendHello();
  }

  Future<void> suspendDiscovery() async {
    _running = false;
    ++_listenerGeneration;
    _discovery.cancel(reason: 'Discovery paused · app not active');
    _helloTimer?.cancel(); _conductorWatchdog?.cancel();
    _outputStatusTimer?.cancel(); _disconnectTimer?.cancel();
    client.myIndex.removeListener(_onSlotChanged);
    client.singerSeat.removeListener(_onIdentityChanged);
    client.singerPart.removeListener(_onIdentityChanged);
    final subscription = _recvSubscription; _recvSubscription = null;
    final incoming = _recvSocket; _recvSocket = null;
    final outgoing = _socket; _socket = null;
    incoming?.close();
    _unlockConductor(reason: 'app left foreground');
    await _beforeDiscoveryCleanup?.call();
    await subscription?.cancel();
    await outgoing?.close();
  }

  void _sendBestEffort(
    OSCMessage msg, {
    InternetAddress? destination,
    int port = _oscPort,
    required String category,
  }) {
    final socket = _socket;
    if (socket == null) return;

    Future<int> sendFuture;
    if (destination == null) {
      sendFuture = socket.send(msg);
    } else {
      sendFuture = socket.sendTo(msg, dest: destination, port: port);
    }

    unawaited(
      sendFuture.catchError((Object error) {
        _record(category, 'Send failed', <String, Object?>{
          'error': error.toString(),
        });
        return 0;
      }),
    );
  }

  void _enqueueDispatch(_InboundDatagram datagram, {required bool Function() current}) {
    if (!_running || !current()) return;
    if (datagram.message.address == '/panic/all-stop' ||
        datagram.message.address == '/audio/stop' ||
        datagram.message.address == '/flash/off') {
      unawaited(_dispatch(datagram));
      return;
    }
    _dispatchQueue = _dispatchQueue.then((_) async {
      if (_running && current()) await _dispatch(datagram);
    }).catchError(
      (Object error, StackTrace stack) {
        _record('dispatch', 'Dispatch error', <String, Object?>{
          'error': error.toString(),
        });
      },
    );
  }

  void _registerPrimerKey(String key) {
    _primerDedupTimers[key]?.cancel();
    _primerDedupTimers[key] = Timer(_primerDedupHold, () {
      _primerDedupTimers.remove(key);
    });
  }

  bool _shouldSkipPrimer(String? key) {
    if (key == null) return false;

    _primerDedupTimers.removeWhere((entryKey, timer) {
      final active = timer.isActive;
      if (!active) timer.cancel();
      return !active;
    });

    final existing = _primerDedupTimers[key];
    if (existing != null && existing.isActive) {
      return true;
    }
    return false;
  }

  bool _isDuplicateCueId(String cueId, DateTime now) {
    _recentCueIds.removeWhere(
      (_, timestamp) => now.difference(timestamp) > _cueIdTtl,
    );

    if (_recentCueIds.containsKey(cueId)) {
      return true;
    }

    _recentCueIds[cueId] = now;
    while (_recentCueIds.length > _maxCueIdCacheSize) {
      _recentCueIds.remove(_recentCueIds.keys.first);
    }
    return false;
  }

  bool _validateEnvelope(
    _CueEnvelope envelope,
    _InboundDatagram datagram, {
    required bool requiresSlot,
  }) {
    if (envelope.protocolVersion != kConcertProtocolVersion) {
      _protocolMismatchCount += 1;
      _setCueRoutingIssue(
        'Protocol mismatch: expected v$kConcertProtocolVersion, got v${envelope.protocolVersion}',
      );
      _record(
        'protocol',
        'Dropped cue due to protocol mismatch',
        <String, Object?>{
          'expected': kConcertProtocolVersion,
          'received': envelope.protocolVersion,
          'cueId': envelope.cueId,
        },
      );
      return false;
    }

    final lockedSession = _lockedShowSessionId;
    if (lockedSession == null || lockedSession != envelope.showSessionId) {
      _setCueRoutingIssue(
        lockedSession == null
            ? 'Cue arrived before session lock completed'
            : 'Session mismatch: expected $lockedSession',
      );
      _record(
        'protocol',
        'Dropped cue due to showSessionId mismatch',
        <String, Object?>{
          'expected': lockedSession,
          'received': envelope.showSessionId,
          'cueId': envelope.cueId,
        },
      );
      return false;
    }

    if (requiresSlot && envelope.slot != client.myIndex.value) {
      _slotMismatchCount += 1;
      _setCueRoutingIssue(
        'Cue for slot ${envelope.slot}, phone is slot ${client.myIndex.value}',
      );
      _record('routing', 'Dropped cue due to slot mismatch', <String, Object?>{
        'address': datagram.message.address,
        'cueId': envelope.cueId,
        'cueSlot': envelope.slot,
        'currentSlot': client.myIndex.value,
        'assignmentAcknowledged': _assignmentAck.isNotEmpty,
        'assignmentStatus': _assignmentStatus,
      });
      return false;
    }

    final now = DateTime.now().toUtc();
    if (_isDuplicateCueId(envelope.cueId, now)) {
      _duplicatesDropped += 1;
      _record('dedupe', 'Dropped duplicate cue', <String, Object?>{
        'cueId': envelope.cueId,
        'seq': envelope.seq,
      });
      _sendAck(
        cueId: envelope.cueId,
        seq: envelope.seq,
        status: _ackStatuses[envelope.cueId] ?? 'pending',
      );
      return false;
    }

    if (_lastProcessedSeq >= 0 && envelope.seq <= _lastProcessedSeq) {
      _outOfOrderDropped += 1;
      _record('ordering', 'Dropped out-of-order cue', <String, Object?>{
        'cueId': envelope.cueId,
        'seq': envelope.seq,
        'lastSeq': _lastProcessedSeq,
      });
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'rejected');
      return false;
    }

    _lastProcessedSeq = envelope.seq;
    _lastAcceptedCueAddress = datagram.message.address;
    _lastAcceptedCueId = envelope.cueId;
    _markConductorHeartbeat();
    _setCueRoutingIssue(null);

    _record('cue', 'Accepted cue', <String, Object?>{
      'address': datagram.message.address,
      'cueId': envelope.cueId,
      'seq': envelope.seq,
    });
    return true;
  }

  Future<void> _playPrimer(
    String fileName,
    double gain, {
    bool sendAck = false,
    String? dedupeKey,
    String? cueId,
    int? seq,
  }) async {
    if (!kPrimerPlaybackEnabled) {
      _record('audio', 'Ignoring primer playback request', <String, Object?>{
        'file': fileName,
      });
      if (sendAck) {
        _sendAck(cueId: cueId, seq: seq);
      }
      return;
    }

    if (_shouldSkipPrimer(dedupeKey)) {
      _record('dedupe', 'Skipping duplicate primer request', <String, Object?>{
        'key': dedupeKey,
      });
      if (sendAck) {
        _sendAck(cueId: cueId, seq: seq);
      }
      return;
    }

    try {
      final generation = _scheduler.generation;
      final sessionId = _scheduler.sessionId;
      final session = await audio_session.AudioSession.instance;
      if (!_scheduler.isCurrent(generation, sessionId)) return;
      await session.setActive(true);
      if (!_scheduler.isCurrent(generation, sessionId)) return;
      final volume = gain.clamp(0.0, 1.0).toDouble();
      final playbackToken = ++_playbackToken;
      await NativeAudio.playPrimerTone(fileName, volume);
      if (!_scheduler.isCurrent(generation, sessionId)) return;

      if (dedupeKey != null) {
        _registerPrimerKey(dedupeKey);
      }

      client.audioPlaying.value = true;
      _scheduleAudioPlayingReset(playbackToken, const Duration(seconds: 4));
    } catch (e) {
      _record('audio', 'Native playback failed', <String, Object?>{
        'error': e.toString(),
      });
      client.audioPlaying.value = false;
      if (sendAck) {
        _sendAck(cueId: cueId, seq: seq, status: 'failed');
      }
      return;
    }

    if (sendAck) {
      _sendAck(cueId: cueId, seq: seq);
    }
  }

  void _scheduleAudioPlayingReset(int playbackToken, Duration duration) {
    _audioResetTimer?.cancel();
    _audioResetTimer = Timer(duration, () {
      if (_playbackToken == playbackToken) {
        client.audioPlaying.value = false;
      }
    });
  }

  void _cancelLightSequence({bool turnOff = false, String? reason}) {
    _lightSequenceToken += 1;
    _lightSequenceTimer?.cancel();
    _lightSequenceTimer = null;
    _activeLightingSummary = null;
    _activeLightingPart = null;
    _activeLightingEventId = null;
    if (reason != null) {
      _record('lighting', 'Cancelled light sequence', <String, Object?>{
        'reason': reason,
      });
    }
    if (turnOff) {
      _lastAppliedLightLevel = -1.0;
      unawaited(
        _applyLightLevel(0.0, force: true).catchError((Object error) {
          _record('torch', 'Blackout could not be verified', {
            'error': '$error',
          });
        }),
      );
    }
  }

  Future<void> _applyLightLevel(
    double level, {
    bool force = false,
    String origin = 'legacy-light-output',
  }) async {
    final clamped = level.clamp(0.0, 1.0).toDouble();
    if (!force && (_lastAppliedLightLevel - clamped).abs() < 0.015) {
      return;
    }
    _lastAppliedLightLevel = clamped;
    client.brightness.value = clamped;
    await _setTorchLevel(clamped, origin: origin);
  }

  void _startLightSequence(
    LightingAssignment assignment, {
    required int eventId,
    required int slot,
    double intensityScale = 1.0,
    String? cueId,
    int? cueSequence,
  }) {
    if (_scheduler.stopped) return;
    _cancelLightSequence(reason: 'starting Trigger #$eventId');
    _activeLightingSummary = assignment.summary;
    _activeLightingPart = assignment.label;
    _activeLightingEventId = eventId;
    final token = _lightSequenceToken;
    final elapsed = Stopwatch()..start();

    Future<void> tick({bool force = false}) async {
      if (token != _lightSequenceToken) {
        return;
      }
      final elapsedMs = elapsed.elapsedMicroseconds / 1000.0;
      final level =
          interpolateLightLevel(assignment.keyframes, elapsedMs) *
          intensityScale;
      try {
        await _applyLightLevel(level, force: force);
      } catch (_) {
        _cancelLightSequence(reason: 'torch output failed');
        if (cueId != null) {
          _sendAck(cueId: cueId, seq: cueSequence, status: 'failed');
        }
        return;
      }
      if (token != _lightSequenceToken) return;
      if (elapsedMs >= assignment.durationMs) {
        _lightSequenceTimer?.cancel();
        _lightSequenceTimer = null;
        _activeLightingSummary = null;
        _activeLightingPart = null;
        _activeLightingEventId = null;
      }
    }

    _record('lighting', 'Starting light sequence', <String, Object?>{
      'eventId': eventId,
      'slot': slot,
      'part': assignment.label,
      'summary': assignment.summary,
      'durationMs': assignment.durationMs.round(),
      'peakLevel': assignment.peakLevel,
    });

    unawaited(tick(force: true));
    _lightSequenceTimer = Timer.periodic(_lightSequenceTick, (_) {
      unawaited(tick());
    });
  }

  Future<void> _playEventMedia({
    String? primerFile,
    String? electronicsAssetKey,
    double? electronicsDurationMs,
    Duration scheduledDelay = Duration.zero,
    double? requestedStartAtMs,
    double? cueReceivedAtMs,
    bool sendAck = false,
    String? dedupeKey,
    String? cueId,
    int? seq,
  }) async {
    final generation = _scheduler.generation;
    final sessionId = _scheduler.sessionId;
    if (_scheduler.stopped) return;
    if (_shouldSkipPrimer(dedupeKey)) {
      _record(
        'dedupe',
        'Skipping duplicate event media request',
        <String, Object?>{'key': dedupeKey},
      );
      if (sendAck) {
        _sendAck(cueId: cueId, seq: seq);
      }
      return;
    }

    if (primerFile == null && electronicsAssetKey == null) {
      if (sendAck) {
        _sendAck(cueId: cueId, seq: seq);
      }
      return;
    }

    try {
      final playbackToken = ++_playbackToken;
      _lastCueReceivedAtMs = cueReceivedAtMs;
      _lastRequestedCueStartAtMs = requestedStartAtMs;
      _lastScheduledAudioDelayMs = scheduledDelay.inMilliseconds;

      if (kPrimerPlaybackEnabled && primerFile != null) {
        await NativeAudio.playPrimerTone(primerFile, 1.0);
      }
      if (electronicsAssetKey != null) {
        _lastNativeAudioSchedule = await NativeAudio.playElectronicsClip(
          electronicsAssetKey,
          1.0,
          startDelay: scheduledDelay,
          requestedStartAtMs: requestedStartAtMs,
        );
        if (!_scheduler.isCurrent(generation, sessionId)) return;
        _record('audio', 'Scheduled electronics clip', <String, Object?>{
          'asset': electronicsAssetKey,
          'delayMs': scheduledDelay.inMilliseconds,
          if (requestedStartAtMs != null)
            'requestedStartAtMs': requestedStartAtMs.round(),
          ...?_lastNativeAudioSchedule,
        });
      }

      if (dedupeKey != null) {
        _registerPrimerKey(dedupeKey);
      }

      client.audioPlaying.value = true;
      final resetMs = (electronicsDurationMs ?? 2000.0).round().clamp(
        2000,
        45000,
      );
      _scheduleAudioPlayingReset(
        playbackToken,
        Duration(milliseconds: resetMs),
      );
    } catch (e) {
      if (!_scheduler.isCurrent(generation, sessionId)) return;
      _record('audio', 'Event media playback failed', <String, Object?>{
        'error': e.toString(),
        if (primerFile != null) 'primer': primerFile,
        if (electronicsAssetKey != null) 'electronics': electronicsAssetKey,
      });
      client.audioPlaying.value = false;
      client.preparation.value = PreparationState(
        status: 'failed',
        showHash: client.runtimePackage.value?.showHash ?? '',
        issue: 'Audio output failed: $e',
      );
      unawaited(stopOutputs(reason: 'audio output failed'));
      if (sendAck) _sendAck(cueId: cueId, seq: seq, status: 'failed');
      return;
    }

    if (sendAck) {
      _sendAck(cueId: cueId, seq: seq);
    }
  }

  Future<void> start() {
    final stopping = _stopping;
    if (stopping != null) return stopping.then((_) => start());
    if (_starting != null) return _starting!;
    if (_running) return Future.value();
    final operation = _startListener();
    _starting = operation;
    return operation.whenComplete(() { if (identical(_starting, operation)) _starting = null; });
  }

  Future<void> _startListener() async {
    _running = true;
    final generation = ++_listenerGeneration;
    _record('lifecycle', 'OSC listener starting');
    client.myIndex.addListener(_onSlotChanged);
    client.singerSeat.addListener(_onIdentityChanged);
    client.singerPart.addListener(_onIdentityChanged);
    unawaited(refreshPreparationDiagnostics());

    try {
      final session = await audio_session.AudioSession.instance;
      await session.setActive(true);
    } catch (e) {
      _record('audio', 'Failed to activate audio session', <String, Object?>{
        'error': e.toString(),
      });
    }

    try {
      await _scheduleRebind(reason: 'startup');
    } catch (e) {
      _running = false;
      rethrow;
    }

    if (!_running || generation != _listenerGeneration) return;
    _startConductorWatchdog();
    _restartHelloTimer(_fastHelloInterval);
    _sendHello();
    _record('lifecycle', 'Listening on 0.0.0.0:$_oscPort');
  }

  OSCMessage? _parseMessage(Uint8List data) {
    int idx = 0;
    final zero = data.indexOf(0, idx);
    if (zero == -1) return null;

    final address = utf8.decode(data.sublist(0, zero));
    idx = (zero + 4) & ~3;
    if (idx >= data.length || data[idx] != 44) return null;

    final tagEnd = data.indexOf(0, idx);
    if (tagEnd == -1) return null;

    final tags = utf8.decode(data.sublist(idx + 1, tagEnd));
    idx = (tagEnd + 4) & ~3;

    final args = <Object>[];
    final byteData = ByteData.sublistView(data);
    for (final tag in tags.split('')) {
      switch (tag) {
        case 'i':
          if (idx + 4 > data.length) return null;
          args.add(byteData.getInt32(idx, Endian.big));
          idx += 4;
          break;
        case 'h':
          if (idx + 8 > data.length) return null;
          args.add(byteData.getInt64(idx, Endian.big));
          idx += 8;
          break;
        case 'f':
          if (idx + 4 > data.length) return null;
          args.add(byteData.getFloat32(idx, Endian.big));
          idx += 4;
          break;
        case 'd':
          if (idx + 8 > data.length) return null;
          args.add(byteData.getFloat64(idx, Endian.big));
          idx += 8;
          break;
        case 's':
          final end = data.indexOf(0, idx);
          if (end == -1) return null;
          args.add(utf8.decode(data.sublist(idx, end)));
          idx = (end + 4) & ~3;
          break;
        case 't':
          if (idx + 8 > data.length) return null;
          final hi = byteData.getUint32(idx, Endian.big);
          final lo = byteData.getUint32(idx + 4, Endian.big);
          args.add((BigInt.from(hi) << 32) | BigInt.from(lo));
          idx += 8;
          break;
        default:
          return null;
      }
    }

    return OSCMessage(address, arguments: List<Object>.from(args));
  }

  Future<void> _setTorchLevel(
    double level, {
    String origin = 'legacy-light-output',
  }) async {
    final command = ++_torchCommandToken;
    try {
      final preview = LocalPreviewController.instance;
      if (level > 0 && (preview.playing || preview.preparing)) {
        await preview.takeLiveControl();
        if (command != _torchCommandToken) return;
      }
      try {
        await _torchChannel.invokeMethod(
          'setTorchLevel',
          torchLevelChannelArguments(level, isIOS: Platform.isIOS, origin: origin),
        );
      } on MissingPluginException {
        if (command != _torchCommandToken) return;
        if (level > 0) {
          await TorchLight.enableTorch();
        } else {
          await TorchLight.disableTorch();
        }
      }
      if (command == _torchCommandToken) {
        client.flashOn.value = level > 0;
        _reportedTorchLevel = level.clamp(0.0, 1.0).toDouble();
        _reportedTorchStatus = 'accepted';
      }
    } catch (e) {
      _record('torch', 'Torch command failed', <String, Object?>{
        'error': e.toString(),
      });
      if (command == _torchCommandToken) {
        client.flashOn.value = false;
        _reportedTorchStatus = 'failed';
      }
      _scheduler.cancel();
      _cancelLightSequence(reason: 'torch output failed');
      client.preparation.value = PreparationState(
        status: 'failed',
        showHash: client.runtimePackage.value?.showHash ?? '',
        issue: 'Flashlight output failed: $e',
      );
      _setCueRoutingIssue(
        'Flashlight output failed; check this phone and prepare again.',
      );
      unawaited(NativeAudio.stopPrimerTone().catchError((Object _) {}));
      client.audioPlaying.value = false;
      _sendHello();
      rethrow;
    }
  }

  Future<void> setTorchLevel(double level) async {
    if (level > 0 &&
        (_scheduler.stopped || client.preparation.value.status == 'ready')) {
      throw StateError(
        'Local light controls are disabled while prepared or stopped.',
      );
    }
    _cancelLightSequence(reason: 'manual torch control');
    await _applyLightLevel(level, force: true, origin: 'manual-torch');
  }

  bool _tryHandleConductorHello(_InboundDatagram datagram) {
    final message = datagram.message;
    if (message.address != '/hello') return false;

    final args = message.arguments;
    if (args.length < 3) return false;
    if (args[0] != 'conductor') return false;

    final protocol = args[1];
    final showSessionId = args[2];
    if (protocol is! int || showSessionId is! String || showSessionId.isEmpty) {
      return false;
    }

    if (protocol != kConcertProtocolVersion) {
      _protocolMismatchCount += 1;
      _record(
        'protocol',
        'Ignored conductor hello due to protocol mismatch',
        <String, Object?>{
          'expected': kConcertProtocolVersion,
          'received': protocol,
          'ip': datagram.address.address,
        },
      );
      return true;
    }
    if (_retiredSessions.contains(showSessionId)) {
      _record('pairing', 'Ignored delayed hello for a retired session');
      return true;
    }

    final trusted = _trustedConductorAddress;
    final trustedPort = _trustedConductorPort;
    final isCurrentTrusted =
        trusted != null &&
        trustedPort != null &&
        trusted.address == datagram.address.address &&
        trustedPort == datagram.port;

    if (trusted == null || trustedPort == null) {
      _lockConductor(datagram.address, datagram.port, showSessionId);
      _sendHello();
      return true;
    }

    if (!isCurrentTrusted) {
      _recordUnknownSender(
        datagram,
        'different conductor endpoint while locked',
      );
      return true;
    }

    if (_lockedShowSessionId != showSessionId) {
      _record(
        'pairing',
        'Trusted conductor started new session; relocking',
        <String, Object?>{
          'oldSessionId': _lockedShowSessionId,
          'newSessionId': showSessionId,
        },
      );
      _lockConductor(datagram.address, datagram.port, showSessionId);
    } else {
      _markConductorHeartbeat();
    }

    return true;
  }

  Future<void> _dispatch(_InboundDatagram datagram) async {
    final message = datagram.message;

    final updatedMessages = List<OSCMessage>.from(client.recentMessages.value)
      ..add(message);
    if (updatedMessages.length > 20) {
      updatedMessages.removeRange(0, updatedMessages.length - 20);
    }
    client.recentMessages.value = updatedMessages;

    if (_tryHandleConductorHello(datagram)) {
      return;
    }

    final trustedSender = _isTrustedSender(datagram);
    if (!trustedSender) {
      _recordUnknownSender(datagram, 'sender is not trusted conductor');
      return;
    }

    if (message.address == '/device/assign') {
      final args = message.arguments;
      if (args.length != 4 ||
          args[0] != _lockedShowSessionId ||
          args[1] != client.deviceId.value ||
          args[2] is! int ||
          (args[2] as int) < 1 ||
          (args[2] as int) > 75 ||
          args[3] is! String ||
          (args[3] as String).isEmpty) {
        return;
      }
      if (_assignmentAck != args[3] || client.myIndex.value != args[2]) {
        final generation = ++_assignmentGeneration;
        final previewStopped = LocalPreviewController.instance
            .invalidateControllerRoute();
        var stoppedSuccessfully = false;
        await stopOutputs(
          reason: 'device assignment changed',
          report: (value) => stoppedSuccessfully = value,
        );
        await previewStopped;
        if (generation != _assignmentGeneration ||
            args[0] != _lockedShowSessionId ||
            args[1] != client.deviceId.value ||
            !_isTrustedSender(datagram)) {
          return;
        }
        if (!stoppedSuccessfully || _reportedTorchStatus == 'failed') {
          _assignmentStatus = 'Assignment blocked: outputs could not stop';
          return;
        }
        client.myIndex.value = args[2] as int;
        _assignmentAck = args[3] as String;
        _assignmentStatus = 'Device route ${client.myIndex.value} acknowledged';
        _record('assignment', 'Acknowledged session device route');
      }
      _sendHello();
      return;
    }
    if (message.address == '/roster/claim') {
      final args = message.arguments;
      if (args.length == 3 &&
          args[0] == _lockedShowSessionId &&
          args[1] == client.singerSeat.value &&
          args[2] is String) {
        if (client.claimedSeat.value != args[2]) {
          final generation = ++_assignmentGeneration;
          await Future.wait([
            LocalPreviewController.instance.invalidateControllerRoute(),
            stopOutputs(reason: 'physical seat assignment changed'),
          ]);
          if (generation == _assignmentGeneration &&
              args[0] == _lockedShowSessionId &&
              args[1] == client.singerSeat.value) {
            client.claimedSeat.value = args[2] as String;
          }
        }
      }
      return;
    }
    if (message.address == '/roster/list') {
      final args = message.arguments;
      if (args.length == 2 &&
          args[0] == _lockedShowSessionId &&
          args[1] is String &&
          (args[1] as String).length < 16000) {
        try {
          final decoded = jsonDecode(args[1] as String);
          if (decoded is List && decoded.length <= 100) {
            final rows = decoded
                .map((row) => Map<String, String>.from(row as Map))
                .toList();
            if (rows.every(
              (row) =>
                  row.containsKey('id') &&
                  row.containsKey('name') &&
                  row.containsKey('part'),
            )) {
              client.singerRoster.value = rows;
              unawaited(client.cacheSingerRoster());
            }
          }
        } catch (_) {
          /* Malformed roster cannot affect cue handling. */
        }
      }
      return;
    }

    if (message.address == '/discover' || message.address == '/ping') {
      _markConductorHeartbeat();
      _sendHello();
      return;
    }

    if (message.address == '/sync') {
      _markConductorHeartbeat();
      if (!_handleStructuredSync(message)) {
        _updateClockOffsetFromSync(message);
      }
      return;
    }

    if (message.address == OscAddress.panicAllStop.value) {
      final envelope = _CueEnvelope.fromOsc(message);
      if (envelope != null) {
        // A valid stop is effective even if an ordinary later sequence arrived first.
        if (envelope.protocolVersion != kConcertProtocolVersion ||
            envelope.showSessionId != _lockedShowSessionId) {
          return;
        }
        _lastProcessedSeq = envelope.seq > _lastProcessedSeq
            ? envelope.seq
            : _lastProcessedSeq;
      } else {
        _markConductorHeartbeat();
      }
      var succeeded = false;
      await stopOutputs(
        latch: true,
        reason: 'panic/all-stop',
        report: (value) => succeeded = value,
      );
      if (envelope != null) {
        _sendAck(
          cueId: envelope.cueId,
          seq: envelope.seq,
          status: succeeded ? 'stopped' : 'failed',
        );
      }
      return;
    }

    if (LiveTapController.instance.ownsOutput && const {
      '/test/control', '/prepare', '/flash/on', '/event/trigger', '/audio/play', '/mic/record',
    }.contains(message.address)) {
      final envelope = _CueEnvelope.fromOsc(message);
      if (envelope != null && _validateEnvelope(envelope, datagram, requiresSlot: true)) {
        _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'failed', detail: 'Live Tap owns phone output');
      }
      return;
    }

    switch (message.address) {
      case '/rehearsal/transport':
        unawaited(_handleBeatTransport(datagram));
        break;
      case '/test/control':
        await _handleDiagnostic(datagram);
        break;
      case '/prepare':
        unawaited(_handlePrepare(datagram));
        break;
      case '/flash/on':
        await _handleFlashOn(datagram);
        break;
      case '/flash/off':
        await _handleFlashOff(datagram);
        break;
      case '/event/trigger':
        await _handleEventTrigger(datagram);
        break;
      case '/audio/play':
        await _handleAudioPlay(datagram);
        break;
      case '/audio/stop':
        await _handleAudioStop(datagram);
        break;
      case '/set-slot':
        await _handleSetSlot(datagram);
        break;
      case '/mic/record':
        await _handleMicRecord(datagram);
        break;
      default:
        _record('dispatch', 'Ignored unsupported address', <String, Object?>{
          'address': message.address,
        });
        break;
    }
  }

  Map<String, dynamic>? _beatRun;

  Future<void> _handleBeatTransport(_InboundDatagram datagram) async {
    final e = _CueEnvelope.fromOsc(datagram.message);
    if (e == null || !_validateEnvelope(e, datagram, requiresSlot: true)) {
      return;
    }
    void ack(String status, [String detail = '']) =>
        _sendAck(cueId: e.cueId, seq: e.seq, status: status, detail: detail);
    int? monitorGeneration;
    bool monitorCommand = false;
    String diagnosticAction = 'invalid';
    try {
      if (e.payload.length != 2 ||
          e.payload[0] != 'beat-rehearsal-1' ||
          e.payload[1] is! String ||
          !cueTimestampIsFresh(e.sentAtMs.toDouble())) {
        throw StateError('Invalid rehearsal command');
      }
      final request = Map<String, dynamic>.from(
        jsonDecode(e.payload[1] as String) as Map,
      );
      final action = request['action'];
      if (['prepare', 'go', 'stop', 'mix'].contains(action)) {
        diagnosticAction = action as String;
      }
      if (action == 'tapOffer') {
        if (!LiveTapController.instance.supported) {
          throw UnsupportedError('This phone uses Fixed Tempo.');
        }
        final offer = Map<String, dynamic>.from(request['offer'] as Map);
        final identity = Map<String, dynamic>.from(offer['identity'] as Map);
        if (identity['deviceID'] != client.deviceId.value || identity['slot'] != client.myIndex.value ||
            identity['seatID'] != client.claimedSeat.value || client.claimedSeat.value.isEmpty ||
            (offer['sessionID'] as String).toLowerCase() != _lockedShowSessionId?.toLowerCase()) {
          final mismatches = <String>[
            if (identity['deviceID'] != client.deviceId.value) 'device',
            if (identity['slot'] != client.myIndex.value) 'route',
            if (client.claimedSeat.value.isEmpty) 'seat not yet claimed'
            else if (identity['seatID'] != client.claimedSeat.value) 'seat',
            if ((offer['sessionID'] as String).toLowerCase() != _lockedShowSessionId?.toLowerCase()) 'session',
          ];
          throw StateError('Live Tap invitation mismatch: ${mismatches.join(', ')}');
        }
        final generation = _assignmentGeneration;
        final seat = client.singerSeat.value;
        final part = client.singerPart.value;
        bool current() => generation == _assignmentGeneration &&
            client.singerSeat.value == seat && client.singerPart.value == part &&
            identity['deviceID'] == client.deviceId.value &&
            identity['slot'] == client.myIndex.value &&
            identity['seatID'] == client.claimedSeat.value &&
            client.claimedSeat.value.isNotEmpty &&
            (offer['sessionID'] as String).toLowerCase() == _lockedShowSessionId?.toLowerCase() &&
            localAdmissionStatus()['admitted'] == true;
        await LiveTapController.instance.acceptAuthorizedOffer(datagram.address.address, offer,
            admissionCurrent: current);
        ack('accepted', 'Assigned invitation received; preparing silently');
        return;
      }
      monitorCommand = ['prepare', 'go', 'stop'].contains(action);
      if (action == 'mix') {
        await _requireBeatAudioSupport();
        final levels = <String, double>{};
        for (final key in [
          'master',
          'electronics',
          'primers',
          'cantamus',
          'metronome',
          'reference',
          'strings',
        ]) {
          final value = request[key] ?? 0;
          if (value is! num || !value.isFinite || value < 0 || value > 1) {
            throw StateError('Invalid phone mix');
          }
          levels[key] = value.toDouble();
        }
        if (LiveTapController.instance.ownsOutput) {
          await LiveTapController.instance.setMix(levels);
        } else {
          await NativeAudio.setPerformanceMix(levels);
        }
        ack('accepted', 'Phone mix applied');
        return;
      }
      if (action == 'stop') {
        var stopped = false;
        await stopOutputs(
          reason: 'rehearsal stop',
          report: (ok) => stopped = ok,
        );
        if (!stopped) throw StateError('Could not stop every output');
        ack('stopped');
        return;
      }
      LiveTapController.instance.requireLegacyOutput();
      if (_scheduler.stopped) throw StateError('Emergency STOP is latched');
      if (action == 'prepare') {
        client.performanceMonitor.preparing(request['run'] as String? ?? '');
        await _requireBeatAudioSupport();
        var cleared = false;
        await stopOutputs(
          reason: 'prepare beat rehearsal',
          report: (ok) => cleared = ok,
        );
        if (!cleared) throw StateError('Previous output did not stop');
        final token = _scheduler.generation, session = _scheduler.sessionId;
        monitorGeneration = token;
        ack('preparing');
        final bytes = await rootBundle.load(
          Platform.isAndroid
              ? 'assets/beat_transport_android.json'
              : 'assets/beat_transport.json',
        );
        final raw = bytes.buffer.asUint8List(
          bytes.offsetInBytes,
          bytes.lengthInBytes,
        );
        if (sha256.convert(raw).toString() != request['hash']) {
          throw StateError('Transport package mismatch');
        }
        final package = Map<String, dynamic>.from(
          jsonDecode(utf8.decode(raw)) as Map,
        );
        final position = (request['position'] as num).toDouble();
        if (!position.isFinite ||
            position < 0 ||
            position >= (package['duration'] as num)) {
          throw StateError('Position outside piece');
        }
        final seat = (package['seats'] as Map)[request['seat']];
        if (seat is! Map) throw StateError('Choose a valid singer seat');
        final resolvedLights = await SpatialLightPlan.resolve(
          request,
          seat['lights'] as List,
          rootBundle,
        );
        final route = request['route'];
        if (!['left', 'stereo', 'right', 'off'].contains(route)) {
          throw StateError('Invalid electronics route');
        }
        final lane = request['lane'];
        if (lane is! String) throw StateError('Missing primer lane');
        final audios = <Map<String, dynamic>>[];
        if (route != 'off') {
          audios.add({
            ...Map<String, dynamic>.from(
              (package['audio'] as Map)[route] as Map,
            ),
            'component': 'electronics',
          });
        }
        final stems = package['stems'] as Map? ?? {};
        for (final entry in {
          'cantamus': lane,
          'metronome': 'metronome',
          'reference': 'reference',
          'strings': 'strings',
        }.entries) {
          if (stems[entry.value] is Map) {
            audios.add({
              ...Map<String, dynamic>.from(stems[entry.value] as Map),
              'component': entry.key,
            });
          }
        }
        if (audios.isNotEmpty) {
          await NativeAudio.prepareAssets(
            audios.map((a) => a['file'] as String).toList(),
            {
              for (final a in audios)
                a['file'] as String: a['sha256'] as String,
            },
            standby: true,
          );
          await NativeAudio.prepareWindow(
            audios.map((a) => a['file'] as String).toList(),
            standby: true,
          );
        }
        await NativeAudio.preparePrimers(standby: true);
        final output = await NativeAudio.outputDiagnostics();
        if (output?['outputReady'] != true) {
          throw StateError('Built-in speaker is not ready');
        }
        if (!_scheduler.isCurrent(token, session)) {
          throw StateError('Preparation cancelled');
        }
        LocalPreviewController.instance.rememberControllerRoute(
          seat: request['seat'] as String,
          lane: lane,
          route: route as String,
          lightPlan: resolvedLights.plan,
          lightLane: resolvedLights.lane,
        );
        _beatRun = {
          ...request,
          'package': package,
          'audios': audios,
          'lightFrames': resolvedLights.frames,
          'generation': token,
          'session': session,
        };
        // Prepared assets do not own the speaker. Private practice remains
        // available until a live GO (or an explicit diagnostic) takes control.
        client.testMode.value = false;
        client.performanceMonitor.prepared(request['run'] as String? ?? '');
        ack('accepted');
        return;
      }
      final run = _beatRun;
      if (action != 'go' ||
          run == null ||
          run['run'] != request['run'] ||
          run['started'] == true ||
          !_scheduler.isCurrent(
            run['generation'] as int,
            run['session'] as String?,
          )) {
        throw StateError('Prepare this exact run first');
      }
      if (_clockStableSamples < 2 ||
          _lastSyncCalibratedAtMs == null ||
          DateTime.now().millisecondsSinceEpoch - _lastSyncCalibratedAtMs! >=
              5000) {
        throw StateError('A fresh stable clock is required');
      }
      final requestedPosition = request['position'];
      if (requestedPosition != null) {
        final duration = ((run['package'] as Map)['duration'] as num)
            .toDouble();
        if (requestedPosition is! num ||
            !requestedPosition.isFinite ||
            requestedPosition < 0 ||
            requestedPosition >= duration) {
          throw StateError('Invalid join position');
        }
        run['position'] = requestedPosition.toDouble();
      }
      final start = (request['startAt'] as num).toDouble();
      if (!cueTimestampIsFresh(e.sentAtMs.toDouble(), startAtMs: start)) {
        throw StateError('Stale start');
      }
      // Drain private audio and visualization before scheduling ANY live
      // output, including light-only routes. Compute lead after the handoff.
      client.performanceMonitor.set(
        PhonePerformancePhase.preparing,
        'Accepting the Mac’s start cue. Keep this screen open.',
      );
      await LocalPreviewController.instance.takeLiveControl();
      if (!_scheduler.isCurrent(
        run['generation'] as int,
        run['session'] as String?,
      )) {
        return;
      }
      final delay = playbackDelayForStartAtMs(start);
      double offset(String key) {
        final value = run[key] ?? 0;
        if (value is! num || !value.isFinite || value.abs() > 2000) {
          throw StateError('Invalid seat timing offset');
        }
        return value.toDouble() / 1000;
      }

      final audioOffset = offset('audioOffsetMs');
      final lightOffset = offset('lightOffsetMs');
      final lightsEnabled = run['lights'] != false;
      if (delay.inMilliseconds < 20) {
        throw StateError('Insufficient scheduling lead; prepare again');
      }
      run['started'] = true;
      final package = run['package'] as Map,
          position = (run['position'] as num).toDouble();
      final token = _scheduler.generation, session = _scheduler.sessionId;
      final audios = (run['audios'] as List).cast<Map>();
      final clock = Stopwatch()..start();
      for (final audio in audios) {
        if (!_scheduler.isCurrent(token, session)) return;
        final sourceOrigin = (audio['offsetSeconds'] as num? ?? 0).toDouble();
        final sourceSeek = (position - sourceOrigin).clamp(
          0.0,
          double.infinity,
        );
        final sourceWait = (sourceOrigin - position).clamp(
          0.0,
          double.infinity,
        );
        await NativeAudio.playElectronicsClip(
          audio['file'] as String,
          1,
          startDelay:
              delay +
              Duration(
                microseconds:
                    ((audioOffset + sourceWait) * 1000000).round() -
                    clock.elapsedMicroseconds,
              ),
          requestedStartAtMs: start + (audioOffset + sourceWait) * 1000,
          offsetSeconds: sourceSeek,
          fadeInSeconds: request['rejoin'] == true ? 0.08 : 0,
        );
      }
      if (!_scheduler.isCurrent(token, session)) return;
      void schedule(
        double scoreTime,
        void Function() action, {
        bool catchUp = false,
      }) {
        final micros =
            delay.inMicroseconds +
            ((scoreTime - position) * 1000000).round() -
            clock.elapsedMicroseconds;
        if (micros < 0 && !catchUp) return;
        _scheduler.schedule(
          Duration(microseconds: micros < 0 ? 0 : micros),
          action,
        );
      }

      Future<void> fail(Object error) async {
        if (!_scheduler.isCurrent(token, session)) return;
        await stopOutputs(latch: true, reason: 'rehearsal output failure');
        ack('failed', error.toString());
      }

      final frames = run['lightFrames'] as List;
      double initial = 0;
      for (final frame in frames) {
        final at = (frame[0] as num).toDouble(),
            level = (frame[1] as num).toDouble();
        if (at <= position) {
          initial = level;
        } else {
          schedule(
            at + lightOffset,
            () => unawaited(
              _setTorchLevel(
                lightsEnabled ? level : 0,
              ).catchError((Object error) => fail(error)),
            ),
          );
        }
      }
      final initialLevel = initial;
      schedule(position + lightOffset, () {
        client.audioPlaying.value = audios.isNotEmpty;
        unawaited(
          _setTorchLevel(
            lightsEnabled ? initialLevel : 0,
          ).catchError((Object error) => fail(error)),
        );
      });
      if (run['primers'] == true) {
        for (final item in package['attacks'] as List) {
          final at =
              (((run['dry'] == true ? item['drySeconds'] : null) ??
                          item['seconds'])
                      as num)
                  .toDouble();
          final landmark = (package['primerAttackLandmarkSeconds'] as num? ?? 0)
              .toDouble();
          if (at + landmark < position || item['lane'] != run['lane']) continue;
          final sampleOffset = at < position ? position - at : 0.0;
          final effectiveAt = at < position ? position : at;
          final sample = item[run['dry'] == true ? 'dry' : 'normal'] as String;
          // Wake ahead of the attack; the native hardware clock places its onset.
          final targetMicros =
              delay.inMicroseconds +
              ((effectiveAt + audioOffset - position) * 1000000).round();
          schedule(effectiveAt + audioOffset - 0.25, () {
            final remaining = targetMicros - clock.elapsedMicroseconds;
            if (remaining <= 0) {
              _record(
                'recovery',
                'Skipped late primer; missed attacks are never replayed',
              );
              return;
            }
            unawaited(
              NativeAudio.playPrimerTone(
                sample,
                1,
                startDelay: Duration(microseconds: remaining),
                offsetSeconds: sampleOffset,
              ).catchError((Object error) => fail(error)),
            );
          }, catchUp: true);
        }
      }
      schedule(
        (package['duration'] as num).toDouble() +
            (audioOffset > lightOffset
                ? (audioOffset > 0 ? audioOffset : 0)
                : (lightOffset > 0 ? lightOffset : 0)),
        () => unawaited(stopOutputs(reason: 'rehearsal end')),
      );
      client.performanceMonitor.scheduled(
        run['run'] as String,
        delay - clock.elapsed,
      );
      schedule(
        position,
        () => client.performanceMonitor.performing(run['run'] as String),
        catchUp: true,
      );
      ack('scheduled');
      _sendHello();
    } catch (error) {
      final failure = <String, Object?>{
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'action': diagnosticAction,
        'reason': transportFailureReason(error),
        'generation': _scheduler.generation,
      };
      _transportFailures.add(failure);
      if (_transportFailures.length > 64) _transportFailures.removeAt(0);
      _record('transport', 'Controller command failed', failure);
      if (monitorCommand &&
          client.performanceMonitor.phase != PhonePerformancePhase.error &&
          (monitorGeneration == null ||
              monitorGeneration == _scheduler.generation)) {
        client.performanceMonitor.set(
          PhonePerformancePhase.error,
          'This phone could not accept the controller cue. Ask the operator to check it.',
        );
      }
      ack('failed', error.toString());
    }
  }

  Future<void> _handleDiagnostic(_InboundDatagram datagram) async {
    final envelope = _CueEnvelope.fromOsc(datagram.message);
    if (envelope == null ||
        !_validateEnvelope(envelope, datagram, requiresSlot: true)) {
      return;
    }
    final args = envelope.payload;
    if (_scheduler.stopped ||
        args.length != 3 ||
        args[0] != 'test-output-1' ||
        !cueTimestampIsFresh(envelope.sentAtMs.toDouble())) {
      _sendAck(
        cueId: envelope.cueId,
        seq: envelope.seq,
        status: 'rejected',
        detail: _scheduler.stopped
            ? 'Phone STOP is latched. Start a fresh session.'
            : 'Diagnostic command is invalid or outside the clock freshness window.',
      );
      return;
    }
    try {
      final action = args[1];
      if (action == 'enter') {
        if (client.preparation.value.status == 'ready') {
          throw StateError('Production preparation must be cleared first.');
        }
        var cleared = false;
        await stopOutputs(
          reason: 'enter isolated TEST',
          report: (value) => cleared = value,
        );
        if (!cleared) {
          throw StateError(
            'Cannot enter TEST: previous outputs could not be stopped.',
          );
        }
        final generation = _scheduler.generation;
        final session = _scheduler.sessionId;
        client.testMode.value = true;
        _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'preparing');
        await NativeAudio.preparePrimers();
        // Confirm the actual output route before acknowledging TEST. A USB
        // media preview or muted speaker must not briefly appear test-ready.
        await refreshPreparationDiagnostics(loadPackage: false);
        if (!_scheduler.isCurrent(generation, session) ||
            !client.testMode.value) {
          if (session != _scheduler.sessionId) return;
          throw StateError(
            'TEST preparation cancelled: $_lastOutputStopReason',
          );
        }
      } else {
        if (!client.testMode.value) {
          throw StateError('Enter TEST before auditioning.');
        }
        final generation = _scheduler.generation;
        final session = _scheduler.sessionId;
        if (action == 'primer') {
          final file = args[2];
          if (file is! String ||
              !RegExp(
                r'^Short([1-9]|[1-3][0-9]|4[0-7])(_dry)?\.mp3$',
              ).hasMatch(file)) {
            throw StateError(
              'Only validated four-second primers may be auditioned.',
            );
          }
          await NativeAudio.playPrimerTone(file, 1);
          if (!_scheduler.isCurrent(generation, session)) return;
          client.audioPlaying.value = true;
          _scheduleAudioPlayingReset(
            ++_playbackToken,
            const Duration(seconds: 4),
          );
        } else if (action == 'light') {
          await _applyLightLevel(0.5, force: true);
          if (!_scheduler.isCurrent(generation, session)) return;
          _scheduler.schedule(const Duration(milliseconds: 500), () {
            unawaited(
              _applyLightLevel(0, force: true).catchError((Object error) {
                _sendAck(
                  cueId: envelope.cueId,
                  seq: envelope.seq,
                  status: 'failed',
                );
              }),
            );
          });
        } else {
          throw StateError('Unsupported diagnostic action.');
        }
      }
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'accepted');
    } catch (error) {
      await stopOutputs(reason: 'TEST output failed');
      _record('test', 'Diagnostic failed', {'error': '$error'});
      _sendAck(
        cueId: envelope.cueId,
        seq: envelope.seq,
        status: 'failed',
        detail: '$error',
      );
    }
  }

  Future<void> _handleFlashOn(_InboundDatagram datagram) async {
    final envelope = _CueEnvelope.fromOsc(datagram.message);
    if (envelope == null) {
      return;
    }
    if (!_validateEnvelope(envelope, datagram, requiresSlot: true)) {
      return;
    }
    if (_scheduler.stopped ||
        client.preparation.value.status != 'ready' ||
        !cueTimestampIsFresh(envelope.sentAtMs.toDouble())) {
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'rejected');
      return;
    }
    if (envelope.payload.isEmpty || envelope.payload[0] is! num) {
      return;
    }

    final intensity = (envelope.payload[0] as num).toDouble();
    try {
      _cancelLightSequence(reason: 'direct /flash/on');
      final clamped = intensity.clamp(0.0, 1.0).toDouble();
      await _applyLightLevel(clamped, force: true);
      _sendAck(cueId: envelope.cueId, seq: envelope.seq);
    } catch (e) {
      _record('torch', 'Torch cue failed', <String, Object?>{
        'error': e.toString(),
      });
      client.flashOn.value = false;
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'failed');
    }
  }

  Future<void> _handleFlashOff(_InboundDatagram datagram) async {
    final envelope = _CueEnvelope.fromOsc(datagram.message);
    if (envelope == null) {
      return;
    }
    if (!_validateEnvelope(envelope, datagram, requiresSlot: true)) {
      return;
    }

    try {
      _scheduler.cancel();
      await LiveTapController.instance.stop('Controller blackout');
      _cancelLightSequence(reason: 'direct /flash/off');
      await _applyLightLevel(0.0, force: true, origin: 'controller-blackout');
      _sendAck(cueId: envelope.cueId, seq: envelope.seq);
    } catch (e) {
      _record('torch', 'Torch off cue failed', <String, Object?>{
        'error': e.toString(),
      });
      client.flashOn.value = false;
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'failed');
    }
  }

  Future<void> _handleEventTrigger(_InboundDatagram datagram) async {
    final envelope = _CueEnvelope.fromOsc(datagram.message);
    if (envelope == null) {
      return;
    }
    if (!_validateEnvelope(envelope, datagram, requiresSlot: true)) {
      return;
    }

    if (envelope.payload.isEmpty || envelope.payload[0] is! int) {
      return;
    }

    final eventId = envelope.payload[0] as int;
    final componentMode = _componentModeFromPayload(envelope.payload);
    final cueReceivedAtMs = DateTime.now().millisecondsSinceEpoch.toDouble();
    double? startAtMs;
    if (envelope.payload.length >= 2 && envelope.payload[1] is num) {
      startAtMs = (envelope.payload[1] as num).toDouble();
    }
    final prep = client.preparation.value;
    if (envelope.payload.length < 7 ||
        client.testMode.value ||
        _scheduler.stopped ||
        prep.status != 'ready' ||
        prep.eventId != eventId ||
        envelope.payload[3] != kReleaseCapability ||
        envelope.payload[4] != prep.showHash ||
        envelope.payload[5] != _transportEpoch ||
        !cueTimestampIsFresh(
          envelope.sentAtMs.toDouble(),
          startAtMs: startAtMs,
        )) {
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'rejected');
      _setCueRoutingIssue(
        'Cue rejected: prepare this section, package, and session first.',
      );
      return;
    }
    final scaleRaw = envelope.payload[6];
    if (scaleRaw is! num || !scaleRaw.toDouble().isFinite) {
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'rejected');
      return;
    }
    final intensityScale = scaleRaw.toDouble().clamp(0.0, 1.0);
    final events = client.eventRecipes.value;

    EventRecipe? event;
    for (final candidate in events) {
      if (candidate.id == eventId) {
        event = candidate;
        break;
      }
    }

    if (event == null) {
      _record('event', 'Unknown event ID', <String, Object?>{
        'eventId': eventId,
      });
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'rejected');
      return;
    }

    final slot = client.myIndex.value;
    final wantsAudio = componentMode != _EventTriggerComponentMode.lightingOnly;
    final wantsLighting = componentMode != _EventTriggerComponentMode.audioOnly;
    final primerAssignment = wantsAudio && kPrimerPlaybackEnabled
        ? client.assignmentForSlot(event, slot)
        : null;
    final electronicsAssignment = wantsAudio
        ? client.electronicsForSlot(event, slot)
        : null;
    final lightingAssignment = wantsLighting
        ? client.lightingForSlot(event, slot)
        : null;
    if (primerAssignment == null &&
        electronicsAssignment == null &&
        lightingAssignment == null) {
      _record('event', 'No event media for slot', <String, Object?>{
        'eventId': eventId,
        'slot': slot,
        'componentMode': componentMode.name,
      });
      _sendAck(cueId: envelope.cueId, seq: envelope.seq);
      return;
    }

    _record('event', 'Resolved event media', <String, Object?>{
      'eventId': eventId,
      'slot': slot,
      'componentMode': componentMode.name,
      if (primerAssignment != null) 'primer': primerAssignment.sample,
      if (electronicsAssignment != null)
        'electronics': electronicsAssignment.sample,
      if (lightingAssignment != null) 'lighting': lightingAssignment.summary,
    });

    final delay = playbackDelayForStartAtMs(startAtMs);
    final dedupeKey = envelope.cueId;
    _scheduler.cancel(); // A newer GO supersedes any not-yet-started GO.
    if (lightingAssignment != null) {
      _scheduler.schedule(delay, () {
        _startLightSequence(
          lightingAssignment,
          eventId: eventId,
          slot: slot,
          intensityScale: intensityScale,
          cueId: envelope.cueId,
          cueSequence: envelope.seq,
        );
      });
    }
    if (!wantsAudio ||
        (primerAssignment == null && electronicsAssignment == null)) {
      _sendAck(cueId: envelope.cueId, seq: envelope.seq);
      return;
    }
    // The monotonic timer owns pending starts; STOP can cancel them before any native call.
    _scheduler.schedule(delay, () {
      unawaited(
        _playEventMedia(
          primerFile: primerAssignment?.sample,
          electronicsAssetKey: electronicsAssignment?.sample,
          electronicsDurationMs: electronicsAssignment?.durationMs,
          requestedStartAtMs: startAtMs,
          cueReceivedAtMs: cueReceivedAtMs,
          sendAck: true,
          dedupeKey: dedupeKey,
          cueId: envelope.cueId,
          seq: envelope.seq,
        ),
      );
    });
    _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'scheduled');
  }

  Future<void> _handleAudioPlay(_InboundDatagram datagram) async {
    final envelope = _CueEnvelope.fromOsc(datagram.message);
    if (envelope == null) {
      return;
    }
    if (!_validateEnvelope(envelope, datagram, requiresSlot: true)) {
      return;
    }

    if (envelope.payload.length < 2) {
      return;
    }

    final file = envelope.payload[0];
    final gain = envelope.payload[1];
    if (file is! String || gain is! num) {
      return;
    }

    double? startAtMs;
    if (envelope.payload.length >= 3 && envelope.payload[2] is num) {
      startAtMs = (envelope.payload[2] as num).toDouble();
    }
    if (client.testMode.value ||
        _scheduler.stopped ||
        client.preparation.value.status != 'ready' ||
        !cueTimestampIsFresh(
          envelope.sentAtMs.toDouble(),
          startAtMs: startAtMs,
        )) {
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'rejected');
      return;
    }

    final delay = playbackDelayForStartAtMs(startAtMs);
    final cueReceivedAtMs = DateTime.now().millisecondsSinceEpoch.toDouble();
    final primerFile = resolvePrimerAudioPlayFile(file);
    final bundledAssetKey = primerFile == null
        ? resolveBundledAudioPlayAssetKey(file)
        : null;

    if (primerFile != null && !kPrimerPlaybackEnabled) {
      _record('audio', 'Ignoring direct primer cue', <String, Object?>{
        'file': file,
        'slot': envelope.slot,
      });
      _sendAck(cueId: envelope.cueId, seq: envelope.seq);
      return;
    }

    if (primerFile == null && bundledAssetKey == null) {
      _record('audio', 'Unsupported /audio/play request', <String, Object?>{
        'file': file,
        'slot': envelope.slot,
      });
      _sendAck(cueId: envelope.cueId, seq: envelope.seq);
      return;
    }

    if (primerFile != null) {
      _scheduler.schedule(delay, () {
        unawaited(
          _playPrimer(
            primerFile,
            gain.toDouble(),
            sendAck: true,
            cueId: envelope.cueId,
            seq: envelope.seq,
          ),
        );
      });
      return;
    }

    _scheduler.schedule(delay, () {
      unawaited(
        _playEventMedia(
          electronicsAssetKey: bundledAssetKey,
          requestedStartAtMs: startAtMs,
          cueReceivedAtMs: cueReceivedAtMs,
          sendAck: true,
          cueId: envelope.cueId,
          seq: envelope.seq,
        ),
      );
    });
    _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'scheduled');
  }

  Future<void> _handleAudioStop(_InboundDatagram datagram) async {
    final envelope = _CueEnvelope.fromOsc(datagram.message);
    if (envelope == null) {
      return;
    }
    if (!_validateEnvelope(envelope, datagram, requiresSlot: true)) {
      return;
    }

    var succeeded = false;
    await stopOutputs(
      reason: 'audio/stop',
      report: (value) => succeeded = value,
    );
    _sendAck(
      cueId: envelope.cueId,
      seq: envelope.seq,
      status: succeeded ? 'stopped' : 'failed',
    );
  }

  Future<void> _handleSetSlot(_InboundDatagram datagram) async {
    // Legacy unacknowledged changes cannot alter a device-owned route.
    _record(
      'assignment',
      'Ignored legacy set-slot; requires device assignment',
    );
  }

  Future<void> _handleMicRecord(_InboundDatagram datagram) async {
    final envelope = _CueEnvelope.fromOsc(datagram.message);
    if (envelope == null) {
      return;
    }
    if (!_validateEnvelope(envelope, datagram, requiresSlot: true)) {
      return;
    }

    if (envelope.payload.isEmpty || envelope.payload[0] is! num) {
      return;
    }

    final durationSec = (envelope.payload[0] as num).toDouble();
    if (!kEnableMic) {
      _record('mic', 'Mic disabled (stub)');
      _sendAck(cueId: envelope.cueId, seq: envelope.seq);
      return;
    }

    final audioStream = _mic.start(sampleRate: 44100);
    await _micSubscription?.cancel();
    _micSubscription = audioStream.listen((_) {});
    client.recording.value = true;

    Timer(Duration(milliseconds: (durationSec * 1000).toInt()), () async {
      await _micSubscription?.cancel();
      _micSubscription = null;
      await _mic.stop();
      client.recording.value = false;
    });

    _sendAck(cueId: envelope.cueId, seq: envelope.seq);
  }

  Future<void> playLocalPrimer(String fileName, double gain) async {
    if (client.testMode.value ||
        client.preparation.value.status == 'ready' ||
        _scheduler.stopped) {
      return;
    }
    await _playPrimer(fileName, gain, sendAck: false);
  }

  Future<void> playLocalLightingPreview(
    LightingAssignment assignment, {
    required int eventId,
  }) async {
    if (client.testMode.value ||
        client.preparation.value.status == 'ready' ||
        _scheduler.stopped) {
      return;
    }
    _startLightSequence(
      assignment,
      eventId: eventId,
      slot: client.myIndex.value,
    );
  }

  Future<void> playLocalElectronicsPreview(
    String assetKey, {
    double? durationMs,
  }) async {
    if (client.testMode.value ||
        client.preparation.value.status == 'ready' ||
        _scheduler.stopped) {
      return;
    }
    await _playEventMedia(
      electronicsAssetKey: assetKey,
      electronicsDurationMs: durationMs,
      sendAck: false,
    );
  }

  /// Read-only pairing evidence, not native audio READY or a reservation.
  /// Later route/session changes continue to request STOP normally.
  Map<String, Object> localAdmissionStatus({DateTime? now}) {
    final controllerTrusted =
        _trustedConductorAddress != null &&
        _trustedConductorPort != null &&
        (_lockedShowSessionId?.isNotEmpty ?? false) &&
        _lockedShowSessionId == _scheduler.sessionId;
    final heartbeatAge = _lastConductorHeartbeat == null
        ? null
        : (now ?? DateTime.now()).difference(_lastConductorHeartbeat!);
    final heartbeatFresh = heartbeatAge != null &&
        !heartbeatAge.isNegative && heartbeatAge < _conductorTimeout;
    final routeAcknowledged = _assignmentAck.isNotEmpty &&
        client.myIndex.value >= 1 && client.myIndex.value <= 75;
    final seatClaimed = client.singerSeat.value.isNotEmpty &&
        client.claimedSeat.value.isNotEmpty;
    final readyForLocalLifecycle = controllerTrusted && heartbeatFresh &&
        routeAcknowledged && _outputStopsPending == 0;
    return {
      'discoveryListening': discoveryListening,
      'discoveryRecovering': _discovery.active,
      'liveTapOwnsOutput': LiveTapController.instance.ownsOutput,
      'clockStableSamples': _clockStableSamples,
      'clockAgeMs': _lastSyncCalibratedAtMs == null ? -1 : DateTime.now().millisecondsSinceEpoch - _lastSyncCalibratedAtMs!,
      'controllerTrusted': controllerTrusted,
      'heartbeatFresh': heartbeatFresh,
      'routeAcknowledged': routeAcknowledged,
      'seatClaimed': seatClaimed,
      'outputStopsPending': _outputStopsPending,
      'readyForLocalLifecycle': readyForLocalLifecycle,
      'admitted': readyForLocalLifecycle && seatClaimed,
    };
  }

  Future<void> enterLiveTap() async {
    await LiveTapController.instance.enter(stopExisting: () async {
      // Revoke fixed-tempo readiness before any asynchronous output drain. Its
      // intentionally stopped native window cannot authorize or fail Live Tap.
      // An earlier in-flight fixed preparation must not restore that readiness.
      _prepareGeneration++;
      client.preparation.value = PreparationState(
        showHash: client.runtimePackage.value?.showHash ?? '',
        issue: 'Live Tap owns output. Exit and prepare a fresh fixed-tempo run.',
      );
      await LocalPreviewController.instance.takeLiveControl();
      var stopped = false;
      await stopOutputs(stopLiveTap: false, reason: 'Entering Live Tap', report: (ok) => stopped = ok);
      if (!stopped) throw StateError('Could not confirm all previous outputs stopped');
    });
  }

  Future<void> stopOutputs({
    bool stopLiveTap = true,
    bool latch = false,
    required String reason,
    void Function(bool)? report,
  }) async {
    _outputStopsPending++;
    try {
      var succeeded = true;
      if (LiveTapController.instance.ownsOutput) {
        _record('live-tap-stop', 'Output stop requested while Live Tap owns output', {
          'reason': liveTapStopReasonCategory(reason),
          'stopLiveTap': stopLiveTap,
          'latch': latch,
        });
      }
      final monitorPhase = client.performanceMonitor.phase;
      final monitorStop =
          reason != 'prepare beat rehearsal' &&
          monitorPhase != PhonePerformancePhase.idle;
      if (monitorStop) {
        client.performanceMonitor.set(
          PhonePerformancePhase.stopping,
          'Cancelling cues and stopping this phone’s outputs.',
        );
      }
      final monitorRevision = client.performanceMonitor.revision;
      _beatRun = null;
      _lastOutputStopReason = reason;
      client.testMode.value = false;
      _scheduler.cancel(latch: latch);
      _prepareGeneration++;
      client.stopped.value = _scheduler.stopped;
      _playbackToken++;
      _audioResetTimer?.cancel();
      for (final timer in _primerDedupTimers.values) {
        timer.cancel();
      }
      _primerDedupTimers.clear();
      _cancelLightSequence(reason: reason);
      client.brightness.value = 0;
      client.audioPlaying.value = false;
      if (latch) {
        client.preparation.value = PreparationState(
          status: 'failed',
          showHash: client.runtimePackage.value?.showHash ?? '',
          issue: 'Stopped. Start a fresh session and prepare on the Mac.',
        );
      }
      await Future.wait<void>([
        if (stopLiveTap)
          LiveTapController.instance.stop(reason).catchError((Object error) {
            succeeded = false;
          }),
        _setTorchLevel(
          0,
          origin: 'stop:${liveTapStopReasonCategory(reason)}',
        ).catchError((Object error) {
          succeeded = false;
          _record('torch', 'Stop could not verify torch off', {
            'error': '$error',
          });
        }),
        NativeAudio.stopPrimerTone().catchError((Object error) {
          succeeded = false;
          _record('audio', 'Native stop failed', {'error': '$error'});
        }),
      ]);
      if (client.performanceMonitor.revision == monitorRevision &&
          (monitorStop ||
              !succeeded && monitorPhase != PhonePerformancePhase.idle)) {
        client.performanceMonitor.stopped(reason, failed: !succeeded);
      }
      report?.call(succeeded);
      _sendHello();
    } finally {
      _outputStopsPending--;
    }
  }

  void _onIdentityChanged() {
    ++_assignmentGeneration;
    client.claimedSeat.value = '';
    unawaited(stopOutputs(reason: 'Singer identity changed'));
  }

  void _onSlotChanged() {
    unawaited(LocalPreviewController.instance.invalidateControllerRoute());
    unawaited(stopOutputs(reason: 'seat changed'));
    client.preparation.value = PreparationState(
      showHash: client.runtimePackage.value?.showHash ?? '',
      issue: 'Seat changed. Prepare this seat on the Mac.',
    );
    _sendHello();
  }

  Future<void> refreshPreparationDiagnostics({bool loadPackage = true}) async {
    String? packageIssue;
    if (loadPackage) {
      try {
        await client.ensureRuntimePackageLoaded();
      } catch (error) {
        packageIssue = '$error';
      }
    }
    final output = await NativeAudio.outputDiagnostics();
    await NativeAudio.diagnostics();
    _nativeBeatCapability = output?['beatTransportCapability'] as String? ?? '';
    _nativePlatformMetadata = {};
    if (output?['metadataSource'] == 'native-platform-1') {
      for (final key in ['detectedModel', 'osVersion']) {
        final value = output?[key];
        if (value is String && value.trim().isNotEmpty && value.length <= 128) {
          _nativePlatformMetadata[key] = value.trim();
        }
      }
      if (_nativePlatformMetadata.isNotEmpty) {
        _nativePlatformMetadata['metadataSource'] = 'native-platform-1';
      }
    }
    final version = output?['appVersion'];
    final build = output?['buildNumber'];
    if (version is String && build is String) {
      client.buildLabel.value = '$version+$build';
    }
    final previous = client.preparation.value;
    final outputsReady =
        output?['outputReady'] == true &&
        output?['audioRoute'] == 'speaker' &&
        (output?['outputVolume'] as num? ?? 0) > 0 &&
        output?['torchAvailable'] == true &&
        output?['cameraPermission'] == true;
    final hardwareReady = NativeAudio.isWindowReady && outputsReady;
    final wasReady = previous.status == 'ready';
    client.preparation.value = PreparationState(
      status: wasReady && !hardwareReady ? 'failed' : previous.status,
      showHash: client.runtimePackage.value?.showHash ?? previous.showHash,
      eventId: previous.eventId,
      epoch: previous.epoch,
      issue:
          packageIssue ??
          (wasReady && !hardwareReady
              ? 'Check camera permission, phone speaker, and media volume; prepare again.'
              : previous.issue),
      audioRoute: output?['audioRoute'] as String? ?? 'unavailable',
      outputVolume: (output?['outputVolume'] as num? ?? 0).toDouble(),
      outputReady: output?['outputReady'] == true,
      torchAvailable: output?['torchAvailable'] == true,
      cameraPermission: output?['cameraPermission'] == true,
    );
    if ((wasReady && !hardwareReady) ||
        (client.testMode.value && !outputsReady)) {
      final problems = <String>[
        if (output?['audioRoute'] != 'speaker')
          'select the built-in phone speaker',
        if ((output?['outputVolume'] as num? ?? 0) <= 0) 'raise media volume',
        if (output?['cameraPermission'] != true)
          'allow camera access for the flashlight',
        if (output?['torchAvailable'] != true) 'flashlight unavailable',
        if (output?['outputReady'] != true) 'audio output unavailable',
        if (wasReady && !NativeAudio.isWindowReady)
          'section audio is not prepared',
      ];
      await stopOutputs(
        reason: 'phone output readiness lost: ${problems.join('; ')}',
      );
    }
  }

  Future<void> _handlePrepare(_InboundDatagram datagram) async {
    final envelope = _CueEnvelope.fromOsc(datagram.message);
    if (envelope == null ||
        !_validateEnvelope(envelope, datagram, requiresSlot: true)) {
      return;
    }
    final args = envelope.payload;
    if (client.testMode.value ||
        args.length < 4 ||
        args[0] != kReleaseCapability ||
        args[1] is! String ||
        args[2] != _transportEpoch ||
        args[3] is! int ||
        _scheduler.stopped) {
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'rejected');
      return;
    }
    final eventId = args[3] as int;
    _ackStatuses[envelope.cueId] = 'preparing';
    final token = ++_prepareGeneration;
    final generation = _scheduler.generation;
    final session = _scheduler.sessionId;
    bool current() =>
        token == _prepareGeneration &&
        _scheduler.isCurrent(generation, session);
    client.preparation.value = PreparationState(
      showHash: args[1] as String,
      eventId: eventId,
      epoch: _transportEpoch,
    );
    _sendHello();
    try {
      await client.ensureRuntimePackageLoaded();
      if (!current()) return;
      final package = client.runtimePackage.value!;
      if (package.showHash != args[1] || !package.runtimeReady) {
        throw StateError(
          'The show package is mismatched or awaiting musical approval.',
        );
      }
      if (!client.eventRecipes.value.any((event) => event.id == eventId)) {
        throw StateError(
          'The prepared section is missing from this show package.',
        );
      }
      final slot = client.myIndex.value;
      final required = client.eventRecipes.value
          .map((event) => client.electronicsForSlot(event, slot)?.sample)
          .whereType<String>()
          .toSet()
          .toList();
      if (required.any(
        (asset) => !package.requiredAudioAssets.contains(asset),
      )) {
        throw StateError(
          'A seat audio assignment is not in the verified package inventory.',
        );
      }
      await NativeAudio.prepareAssets(required, {
        for (final asset in required) asset: package.audioAssetHashes[asset]!,
      });
      if (!current()) return;
      final events = client.eventRecipes.value;
      final selected = events.indexWhere((event) => event.id == eventId);
      final window = events
          .skip(selected)
          .take(2)
          .map((event) => client.electronicsForSlot(event, slot)?.sample)
          .whereType<String>()
          .toList();
      await NativeAudio.prepareWindow(window);
      if (!current()) return;
      await refreshPreparationDiagnostics(loadPackage: false);
      if (!current()) return;
      final hardware = client.preparation.value;
      if (!hardware.cameraPermission ||
          !hardware.torchAvailable ||
          !hardware.outputReady ||
          hardware.audioRoute != 'speaker' ||
          hardware.outputVolume <= 0 ||
          client.buildLabel.value == 'Build not verified' ||
          !NativeAudio.isWindowReady ||
          !NativeAudio.isReady) {
        throw StateError(
          'Check camera permission, phone speaker, and media volume.',
        );
      }
      client.preparation.value = PreparationState(
        status: 'ready',
        showHash: package.showHash,
        eventId: eventId,
        epoch: _transportEpoch,
        audioRoute: hardware.audioRoute,
        outputVolume: hardware.outputVolume,
        outputReady: hardware.outputReady,
        cameraPermission: hardware.cameraPermission,
        torchAvailable: hardware.torchAvailable,
      );
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'accepted');
    } catch (error) {
      if (!current()) return;
      client.preparation.value = PreparationState(
        status: 'failed',
        showHash: client.runtimePackage.value?.showHash ?? '',
        eventId: eventId,
        epoch: _transportEpoch,
        issue: '$error',
      );
      _sendAck(cueId: envelope.cueId, seq: envelope.seq, status: 'failed');
    }
    _sendHello();
  }

  Future<void> testTorch() async {
    if (client.testMode.value ||
        _scheduler.stopped ||
        client.preparation.value.status == 'ready') {
      return;
    }
    await _applyLightLevel(0.3, force: true);
    _scheduler.schedule(const Duration(milliseconds: 500), () {
      unawaited(
        _applyLightLevel(0, force: true).catchError((Object error) {
          _record('torch', 'Light test could not switch off', {
            'error': '$error',
          });
        }),
      );
    }, maximumLateness: const Duration(days: 1));
  }

  Future<void> testSpeaker() async {
    if (client.testMode.value ||
        _scheduler.stopped ||
        client.preparation.value.status == 'ready') {
      return;
    }
    const channel = MethodChannel('ai.keex.flashlights/audioNative');
    final result = await channel.invokeMapMethod<String, dynamic>(
      'playTestTone',
      {'volume': 0.15, 'durationMs': 500},
    );
    if (result == null ||
        result['mode'] == 'failed' ||
        result['error'] != null) {
      throw StateError(
        'Speaker check could not play. Check the phone audio output.',
      );
    }
  }

  void _restartHelloTimer(Duration interval) {
    if (_currentHelloInterval == interval && _helloTimer?.isActive == true) {
      return;
    }
    _helloTimer?.cancel();
    _currentHelloInterval = interval;
    _helloTimer = Timer.periodic(interval, (_) => _sendHello());
  }

  Map<String, String> _nativePlatformMetadata = {};
  String _assignmentAck = '';
  int _assignmentGeneration = 0;
  String _assignmentStatus = 'Waiting for controller assignment';

  OSCMessage _helloMessage() {
    return OSCMessage(
      '/hello',
      arguments: <Object>[
        client.myIndex.value,
        client.deviceId.value,
        kConcertProtocolVersion,
        _lockedShowSessionId ?? '',
        client.buildLabel.value,
        kReleaseCapability,
        client.preparation.value.showHash,
        client.preparation.value.status,
        _transportEpoch,
        client.preparation.value.eventId,
        'test-output-1',
        jsonEncode({
          'seat': client.singerSeat.value,
          'name': client.singerName.value,
          'part': client.singerPart.value,
          'platform': Platform.isIOS
              ? 'iOS'
              : Platform.isAndroid
              ? 'Android'
              : 'Other',
          'model': client.phoneModelNote.value,
          ..._nativePlatformMetadata,
          'resilience': 'available-ensemble-1',
          'assignment': 'device-route-1',
          'lightRouting': SpatialLightPlan.version,
          'assignmentAck': _assignmentAck,
          'beatAudio': _nativeBeatCapability,
          'liveTap': LiveTapController.instance.supported ? 'flock-live-tap-wire-1.2.1' : 'unsupported',
          'liveTapMode': LiveTapController.instance.ownsOutput ? 'exclusive' : 'off',
          'beatRun': _beatRun?['run'] as String? ?? '',
          'beatStarted': '${_beatRun?['started'] == true}',
          'clockReady':
              '${_clockStableSamples >= 2 && _lastSyncCalibratedAtMs != null && DateTime.now().millisecondsSinceEpoch - _lastSyncCalibratedAtMs! < 5000}',
        }),
      ],
    );
  }

  @visibleForTesting
  OSCMessage helloMessageForTesting() => _helloMessage();

  void _sendHello() {
    final socket = _socket;
    if (socket == null) return;

    final msg = _helloMessage();

    final conductor = _trustedConductorAddress;
    final conductorPort = _trustedConductorPort;
    if (conductor != null && conductorPort != null) {
      _sendBestEffort(
        msg,
        destination: conductor,
        port: conductorPort,
        category: 'hello',
      );
      _record('hello', 'Sent /hello to trusted conductor', <String, Object?>{
        'ip': conductor.address,
        'port': conductorPort,
      });
      return;
    }

    _sendBestEffort(msg, category: 'hello');
    _record('hello', 'Broadcasting /hello while unpaired');
  }

  void _sendAck({
    String? cueId,
    int? seq,
    String status = 'accepted',
    String detail = '',
  }) {
    final msg = OSCMessage(
      '/ack',
      arguments: <Object>[
        client.myIndex.value,
        client.deviceId.value,
        cueId ?? '',
        seq ?? -1,
        _lockedShowSessionId ?? '',
        kConcertProtocolVersion,
        status,
        _transportEpoch,
        detail.length > 400 ? detail.substring(0, 400) : detail,
      ],
    );
    if (cueId != null) {
      _ackStatuses[cueId] = status;
      if (_ackStatuses.length > _maxCueIdCacheSize) {
        _ackStatuses.remove(_ackStatuses.keys.first);
      }
    }
    assert(() {
      testAcknowledgements.add(List<Object>.from(msg.arguments));
      if (testAcknowledgements.length > 100) testAcknowledgements.removeAt(0);
      return true;
    }());

    final conductor = _trustedConductorAddress;
    final conductorPort = _trustedConductorPort;
    if (conductor != null && conductorPort != null) {
      _sendBestEffort(
        msg,
        destination: conductor,
        port: conductorPort,
        category: 'ack',
      );
    } else {
      _sendBestEffort(msg, category: 'ack');
    }
  }

  void sendCustom(String address, List<Object> args) {
    final msg = OSCMessage(address, arguments: args);
    final conductor = _trustedConductorAddress;
    final conductorPort = _trustedConductorPort;

    if (conductor != null && conductorPort != null) {
      _sendBestEffort(
        msg,
        destination: conductor,
        port: conductorPort,
        category: 'custom',
      );
      return;
    }

    _sendBestEffort(msg, category: 'custom');
  }

  Future<void> refreshConnection() async {
    if (!_running) {
      await start();
      return;
    }

    _record('manual', 'Manual refresh requested');
    _unlockConductor(reason: 'manual refresh');
    await _scheduleRebind(reason: 'manual refresh');
    _sendHello();
  }

  Future<void> announcePresence() async {
    if (!_running) {
      await start();
      return;
    }
    _sendHello();
  }

  void send(OscCodable message) {
    final osc = message.toOsc();
    final conductor = _trustedConductorAddress;
    final conductorPort = _trustedConductorPort;

    if (conductor != null && conductorPort != null) {
      _sendBestEffort(
        osc,
        destination: conductor,
        port: conductorPort,
        category: 'typed-send',
      );
      return;
    }

    _sendBestEffort(osc, category: 'typed-send');
  }

  Map<String, Object?> networkDiagnosticsSnapshot() {
    return <String, Object?>{
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'trustedConductorIp': _trustedConductorAddress?.address,
      'trustedConductorPort': _trustedConductorPort,
      'showSessionId': _lockedShowSessionId,
      'protocolVersion': kConcertProtocolVersion,
      'unknownSenderCount': _unknownSenderCount,
      'protocolMismatchCount': _protocolMismatchCount,
      'slotMismatchCount': _slotMismatchCount,
      'duplicatesDropped': _duplicatesDropped,
      'outOfOrderDropped': _outOfOrderDropped,
      'lastProcessedSeq': _lastProcessedSeq,
      'currentSlot': client.myIndex.value,
      'assignmentAcknowledged': _assignmentAck.isNotEmpty,
      'assignmentStatus': _assignmentStatus,
      'cueRoutingIssue': client.cueRoutingIssue.value,
      'lastAcceptedCueAddress': _lastAcceptedCueAddress,
      'lastAcceptedCueId': _lastAcceptedCueId,
      'activeLightingEventId': _activeLightingEventId,
      'activeLightingPart': _activeLightingPart,
      'activeLightingSummary': _activeLightingSummary,
      'lastCueReceivedAtMs': _lastCueReceivedAtMs,
      'lastRequestedCueStartAtMs': _lastRequestedCueStartAtMs,
      'lastScheduledAudioDelayMs': _lastScheduledAudioDelayMs,
      'lastSyncRttMs': _lastSyncRttMs,
      'lastSyncMode': _lastSyncMode,
      'lastSyncCalibratedAtMs': _lastSyncCalibratedAtMs,
      'lastNativeAudioSchedule': _lastNativeAudioSchedule,
      'releaseCapability': kReleaseCapability,
      'showHash': client.preparation.value.showHash,
      'readiness': client.preparation.value.status,
      'preparedEventId': client.preparation.value.eventId,
      'transportEpoch': _transportEpoch,
      'pendingStarts': _scheduler.pendingCount,
      'stopLatched': _scheduler.stopped,
      'helloIntervalSeconds': _currentHelloInterval.inSeconds,
      'transportFailures':
          _transportFailures.map(Map<String, Object?>.from).toList(),
      'events': _eventLog.map((e) => e.toJson()).toList(growable: false),
    };
  }

  String exportNetworkLogJson() {
    return jsonEncode(networkDiagnosticsSnapshot());
  }

  Future<void> stop() {
    if (_stopping != null) return _stopping!;
    final operation = _stopListener();
    _stopping = operation;
    return operation.whenComplete(() { if (identical(_stopping, operation)) _stopping = null; });
  }

  Future<void> _stopListener() async {
    // Revoke output immediately; socket teardown must never delay STOP.
    final outputStop = stopOutputs(latch: true, reason: 'listener stopped');
    final cleanup = suspendDiscovery();
    await outputStop;
    await cleanup;
    _outputStatusTimer?.cancel();
    _running = false;
    client.myIndex.removeListener(_onSlotChanged);
    client.singerSeat.removeListener(_onIdentityChanged);
    client.singerPart.removeListener(_onIdentityChanged);
    await _recvSubscription?.cancel();
    _recvSubscription = null;

    _socket?.close();
    _socket = null;
    _recvSocket?.close();
    _recvSocket = null;

    await _micSubscription?.cancel();
    _micSubscription = null;
    client.recording.value = false;

    try {
      await NativeAudio.stopPrimerTone();
    } catch (_) {
      // best-effort
    }
    _cancelLightSequence(turnOff: false, reason: 'listener stop');
    _lastAppliedLightLevel = -1.0;
    client.audioPlaying.value = false;
    _running = false;

    try {
      await ScreenBrightness.instance.resetApplicationScreenBrightness();
      client.brightness.value = 0;
    } catch (_) {
      // best-effort
    }

    _disconnectTimer?.cancel();
    _helloTimer?.cancel();
    _conductorWatchdog?.cancel();
    _unlockConductor(reason: 'listener stopped');

    _record('lifecycle', 'Listener stopped');
  }

  @visibleForTesting
  Future<void> dispatchForTesting(
    OSCMessage message, {
    String sender = '127.0.0.1',
    int port = 9000,
  }) => _dispatch(
    _InboundDatagram(
      message: message,
      address: InternetAddress(sender),
      port: port,
    ),
  );

  @visibleForTesting
  void disposeForTesting() {
    ++_listenerGeneration;
    _discovery.cancel();
    unawaited(_recvSubscription?.cancel());
    _recvSocket?.close();
    unawaited(_socket?.close());
    _outputStatusTimer?.cancel();
    _running = false;
    _scheduler.cancel();
    _disconnectTimer?.cancel();
    _helloTimer?.cancel();
    _conductorWatchdog?.cancel();
    _lightSequenceTimer?.cancel();
    _audioResetTimer?.cancel();
    for (final timer in _primerDedupTimers.values) {
      timer.cancel();
    }
  }
}

/// The iOS handler understands origin metadata; Android keeps its numeric API.
@visibleForTesting
Object torchLevelChannelArguments(
  double level, {
  required bool isIOS,
  String origin = 'legacy-light-output',
}) => isIOS ? <String, Object>{'level': level, 'origin': origin} : level;

/// Bounded local categories only; never copy a network payload or identity.
@visibleForTesting
String liveTapStopReasonCategory(String reason) {
  const known = {
    'Entering Live Tap',
    'new session',
    'device assignment changed',
    'physical seat assignment changed',
    'seat changed',
    'watchdog timeout',
    'app left foreground',
    'listener stopped',
    'panic/all-stop',
    'audio/stop',
    'rehearsal stop',
    'rehearsal end',
    'Clock freshness expired; revalidation required',
    'Clock discontinuity; revalidation required',
    'audio output failed',
    'rehearsal output failure',
  };
  if (known.contains(reason)) return reason;
  if (reason.startsWith('phone output readiness lost:')) {
    return 'phone output readiness lost';
  }
  return 'other local output stop';
}

/// Retain known reasons, never arbitrary payload, native error or identity text.
/// Existing wire ACK details are unchanged.
String transportFailureReason(Object error) {
  const reasons = <String, String>{
    'Invalid rehearsal command': 'invalid-command',
    'Invalid phone mix': 'invalid-mix',
    'Emergency STOP is latched': 'stop-latched',
    'Transport package mismatch': 'package-mismatch',
    'Choose a valid singer seat': 'invalid-seat',
    'Invalid electronics route': 'invalid-route',
    'Missing primer lane': 'missing-lane',
    'Built-in speaker is not ready': 'output-not-ready',
    'Preparation cancelled': 'prepare-cancelled',
    'Prepare this exact run first': 'run-not-prepared',
    'A fresh stable clock is required': 'clock-not-ready',
    'Previous output did not stop': 'previous-stop-failed',
    'Could not stop every output': 'stop-failed',
  };
  return error is StateError
      ? reasons[error.message] ?? 'other-failure'
      : 'other-failure';
}
