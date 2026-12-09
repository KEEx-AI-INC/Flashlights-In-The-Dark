import 'dart:io' show Platform;
import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:audio_session/audio_session.dart' as audio_session;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:screen_brightness/screen_brightness.dart';

import 'package:flashlights_client/network/osc_listener.dart' as flosc;
// import 'dart:io';
// import 'dart:convert';
// removed discovery code
import 'model/client_state.dart';
import 'model/runtime_package.dart';
// Removed PrimerToneLibrary; native audio handles asset lookup.
import 'native_audio.dart';
import 'performer_view.dart';
import 'local_preview.dart';
import 'live_tap.dart';

const MethodChannel _clientChannel = MethodChannel(
  'ai.keex.flashlights/client',
);

Future<void> _setAppScreenToMaximum() async {
  if (!(Platform.isIOS || Platform.isAndroid)) {
    return;
  }
  try {
    await ScreenBrightness.instance.setApplicationScreenBrightness(1.0);
  } catch (e) {
    debugPrint('[ScreenBrightness] max-screen set failed: $e');
  }
}

Future<void> _requestTorchPermission() async {
  if (!(Platform.isIOS || Platform.isAndroid)) {
    return;
  }

  try {
    await _clientChannel.invokeMethod<bool>('requestCameraPermission');
  } on PlatformException catch (e) {
    debugPrint('[Permissions] camera request failed: $e');
  }
}

/// Native bootstrap that must finish **before** the widget tree is built.
Future<void> _bootstrapNative() async {
  if (Platform.isIOS || Platform.isAndroid) {
    // 1. Ask only for camera permission, which is required for torch control.
    await _requestTorchPermission();
  }

  // Fixed-tempo output intentionally stops when the activity backgrounds.
  // A camera foreground service is neither needed nor valid for audio-only practice.
  if (Platform.isAndroid) {
    const MethodChannel networkChannel = MethodChannel(
      'ai.keex.flashlights/network',
    );
    try {
      await networkChannel.invokeMethod('acquireMulticastLock');
    } on PlatformException catch (e) {
      debugPrint('[MulticastLock] acquire failed: $e');
    }
  }

  // 3. Configure the audio session so event-electronics clips play in silent mode.
  try {
    final session = await audio_session.AudioSession.instance;
    await session.configure(
      audio_session.AudioSessionConfiguration(
        // Mic capture is currently disabled in the concert client, so prefer a
        // straight playback session for reliable loudspeaker routing on iPhone.
        avAudioSessionCategory: audio_session.AVAudioSessionCategory.playback,
        avAudioSessionCategoryOptions:
            audio_session.AVAudioSessionCategoryOptions.mixWithOthers,
        avAudioSessionMode: audio_session.AVAudioSessionMode.defaultMode,
        androidAudioAttributes: audio_session.AndroidAudioAttributes(
          contentType: audio_session.AndroidAudioContentType.sonification,
          usage: audio_session.AndroidAudioUsage.assistanceSonification,
        ),
        androidAudioFocusGainType:
            audio_session.AndroidAudioFocusGainType.gainTransientMayDuck,
        androidWillPauseWhenDucked: false,
      ),
    );
    await session.setActive(true);
  } catch (e) {
    debugPrint('[AudioSession] configuration failed: $e');
  }

  // 4. Warm up the native audio layer before the first cue arrives.
  try {
    await NativeAudio.ensureInitialized();
  } catch (e) {
    debugPrint('[Bootstrap] native audio init failed: $e');
  }

  // 5. Keep the singer-facing screen fully lit while the app is active.
  await _setAppScreenToMaximum();
}

String _generateDeviceId() {
  final random = math.Random.secure();
  const alphabet = '0123456789abcdef';
  String segment(int len) {
    final b = StringBuffer();
    for (var i = 0; i < len; i++) {
      b.write(alphabet[random.nextInt(alphabet.length)]);
    }
    return b.toString();
  }

  return '${segment(8)}-${segment(4)}-4${segment(3)}-a${segment(3)}-${segment(12)}';
}

Future<String> _ensurePersistentDeviceId(SharedPreferences prefs) async {
  final existing = prefs.getString('deviceId')?.trim() ?? '';
  if (existing.isNotEmpty) {
    return existing;
  }
  final generated = _generateDeviceId();
  await prefs.setString('deviceId', generated);
  return generated;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _bootstrapNative();
  final prefs = await SharedPreferences.getInstance();
  final deviceId = await _ensurePersistentDeviceId(prefs);
  client.setDeviceId(deviceId);
  await client.restorePerformerIdentity(prefs);
  final savedSlot = prefs.getInt('lastSlot');
  if (savedSlot != null && client.isAvailableSlot(savedSlot)) {
    client.myIndex.value = savedSlot;
  }
  WakelockPlus.enable();
  runApp(const FlashlightsApp());
}

class FlashlightsApp extends StatelessWidget {
  const FlashlightsApp({super.key, this.startNetwork = true});
  final bool startNetwork;

  @override
  Widget build(BuildContext context) {
    final baseTheme = ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
    );
    return MaterialApp(
      title: 'Flashlights in the Dark',
      debugShowCheckedModeBanner: false,
      theme: baseTheme.copyWith(
        scaffoldBackgroundColor: Colors.transparent,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF8053FF),
          brightness: Brightness.dark,
        ),
        textTheme: baseTheme.textTheme.apply(
          bodyColor: Colors.white,
          displayColor: Colors.white,
        ),
        sliderTheme: baseTheme.sliderTheme.copyWith(
          activeTrackColor: const Color(0xFFB987FF),
          thumbColor: const Color(0xFFB987FF),
          overlayColor: const Color(0xFFB987FF).withValues(alpha: 0.18),
          trackHeight: 4.5,
        ),
      ),
      home: Bootstrap(startNetwork: startNetwork),
    );
  }
}

class Bootstrap extends StatefulWidget {
  const Bootstrap({super.key, this.startNetwork = true});
  final bool startNetwork;

  @override
  State<Bootstrap> createState() => _BootstrapState();
}

class _BootstrapState extends State<Bootstrap> with WidgetsBindingObserver {
  bool _refreshingConnection = false;
  bool _startupComplete = false;
  bool _runtimeForeground = true;
  int _bootstrapGeneration = 0;
  Future<void>? _startupOperation;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.startNetwork) {
      _startupOperation = _startRuntime();
      unawaited(_startupOperation!);
    } else {
      _startupComplete = true;
    }
    unawaited(client.ensureEventRecipesLoaded());
    unawaited(client.ensureShowProfilesLoaded());
    unawaited(_setAppScreenToMaximum());
  }

  Future<void> _startRuntime() async {
    final generation = ++_bootstrapGeneration;
    final liveTap = LiveTapController.instance;
    if (liveTap.supported) {
      liveTap.registerLocalEntry(
        flosc.OscListener.instance.enterLiveTap,
        admissionStatus: flosc.OscListener.instance.localAdmissionStatus,
      );
    }
    try {
      await flosc.OscListener.instance.start();
    } catch (e) {
      debugPrint('[Bootstrap] network startup failed: $e');
      return;
    }
    if (!mounted || !_runtimeForeground || generation != _bootstrapGeneration ||
        !flosc.OscListener.instance.discoveryListening) {
      return;
    }
    // All initial session work, including listener activation, has completed.
    // This is a real completion boundary shared with native mode entry/tests.
    if (liveTap.supported) {
      try {
        await const MethodChannel(
          'ai.keex.flashlights/liveTap',
        ).invokeMethod<void>('bootstrapComplete');
        await liveTap.bootstrapCompleted();
      } catch (e) {
        debugPrint('[Bootstrap] native completion signal failed: $e');
      }
    }
    if (mounted && _runtimeForeground && generation == _bootstrapGeneration &&
        flosc.OscListener.instance.discoveryListening) {
      setState(() => _startupComplete = true);
    }
  }

  @override
  void dispose() {
    if (widget.startNetwork) unawaited(flosc.OscListener.instance.stop());
    unawaited(LocalPreviewController.instance.stop(reset: true));
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _refreshConnection() async {
    if (_refreshingConnection) return;
    setState(() {
      _refreshingConnection = true;
    });
    try {
      await flosc.OscListener.instance.refreshConnection();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Trying to connect to the Flashlights controller.'),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Refresh failed: $e')));
      }
    } finally {
      if (mounted) {
        setState(() {
          _refreshingConnection = false;
        });
      } else {
        _refreshingConnection = false;
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Notification shade / Control Center and focus transitions are temporary;
    // only actual backgrounding ends the foreground performance.
    if (state == AppLifecycleState.inactive) return;
    unawaited(LiveTapController.instance.setForeground(state == AppLifecycleState.resumed));
    unawaited(
      LocalPreviewController.instance.setForeground(
        state == AppLifecycleState.resumed,
      ),
    );
    if (state == AppLifecycleState.resumed) {
      final wasBackgrounded = !_runtimeForeground;
      _runtimeForeground = true;
      if (wasBackgrounded) unawaited(_handleAppResumed());
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      _runtimeForeground = false;
      ++_bootstrapGeneration;
      unawaited(flosc.OscListener.instance.suspendDiscovery());
      unawaited(
        flosc.OscListener.instance.stopOutputs(reason: 'app left foreground'),
      );
      client.preparation.value = PreparationState(
        status: 'failed',
        showHash: client.runtimePackage.value?.showHash ?? '',
        issue:
            'App interrupted. Return to this screen and prepare again on the Mac.',
      );
    }
  }

  Future<void> _handleAppResumed() async {
    await _startupOperation;
    if (!_runtimeForeground || !mounted) return;
    if (!_startupComplete) {
      _startupOperation = _startRuntime();
      await _startupOperation;
      return;
    }
    await _setAppScreenToMaximum();
    if (LiveTapController.instance.ownsOutput) {
      try { await flosc.OscListener.instance.refreshConnection(); }
      catch (e) { debugPrint('[Lifecycle] OSC refresh failed: $e'); }
      return;
    }
    try {
      if (Platform.isIOS) {
        // Native ownership also guards hosted mode entry and lifecycle races.
        await const MethodChannel(
          'ai.keex.flashlights/audio',
        ).invokeMethod<dynamic>('forceSpeaker');
      } else {
        final session = await audio_session.AudioSession.instance;
        await session.setActive(true);
      }
    } catch (e) {
      debugPrint('[Lifecycle] Failed to reactivate AudioSession: $e');
    }
    try {
      await NativeAudio.ensureInitialized();
    } catch (e) {
      debugPrint('[Lifecycle] Native audio reinitialisation failed: $e');
    }
    try {
      await flosc.OscListener.instance.refreshConnection();
    } catch (e) {
      debugPrint('[Lifecycle] OSC refresh failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) =>
      PerformerView(
            state: client,
            refreshing: _refreshingConnection,
            onReconnect: () => unawaited(_refreshConnection()),
            onStop: () async {
              var confirmed = false;
              await flosc.OscListener.instance.stopOutputs(
                latch: true,
                reason: 'singer requested stop',
                report: (value) => confirmed = value,
              );
              if (!confirmed) {
                throw StateError('Native output stop not confirmed');
              }
            },
          );
}
