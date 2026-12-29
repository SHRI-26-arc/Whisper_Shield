import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'app_config.dart';
import 'firebase_options.dart';
import 'models/emergency_incident.dart';
import 'services/emergency_service.dart';
import 'trusted_contacts_screen.dart';

export 'app_config.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );

  runApp(const WhisperShieldApp());
}

// ============================================================
// APP
// ============================================================

class WhisperShieldApp extends StatelessWidget {
  const WhisperShieldApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Whisper Shield',
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF7C4DFF),
        ),
      ),
      home: const HomeScreen(),
    );
  }
}

// ============================================================
// HOME SCREEN
// ============================================================

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // CENTRAL EMERGENCY CORE ENGINE
  final EmergencyService _emergencyService = EmergencyService.instance;

  // COUNTDOWN UI STATE
  Timer? _countdownTimer;
  int _countdown = 5;
  bool _countingDown = false;

  // SECRET PHRASE
  final SpeechToText _speechToText = SpeechToText();
  bool _keywordListening = false;
  String _keywordStatus = 'Starting...';
  bool _shouldKeepKeywordListening = true;

  // ==========================================================
  // INITIALIZATION
  // ==========================================================

  @override
  void initState() {
    super.initState();
    unawaited(_emergencyService.initialize());
    _initializeKeywordSpotting();
    _initializeFirebaseMessaging();
  }

  // ==========================================================
  // FIREBASE CLOUD MESSAGING
  // ==========================================================

  Future<void> _initializeFirebaseMessaging() async {
    try {
      final messaging = FirebaseMessaging.instance;

      final settings = await messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );

      debugPrint(
        'Notification permission: ${settings.authorizationStatus}',
      );

      if (settings.authorizationStatus == AuthorizationStatus.denied) {
        debugPrint('Notification permission denied.');
        return;
      }

      final token = await messaging.getToken();

      if (token != null) {
        debugPrint('FCM DEVICE TOKEN: $token');
      } else {
        debugPrint('FCM token is not available yet.');
      }

      FirebaseMessaging.instance.onTokenRefresh.listen(
        (newToken) {
          debugPrint('REFRESHED FCM TOKEN: $newToken');
        },
      );

      FirebaseMessaging.onMessage.listen(
        (RemoteMessage message) {
          debugPrint(
            'FCM notification received: ${message.notification?.title}',
          );
          debugPrint('FCM message data: ${message.data}');

          if (!mounted) return;

          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                message.notification?.title ?? 'New safety notification',
              ),
            ),
          );
        },
      );
    } catch (error, stackTrace) {
      debugPrint('Firebase Messaging error: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  @override
  void dispose() {
    _shouldKeepKeywordListening = false;
    _countdownTimer?.cancel();
    _speechToText.stop();
    super.dispose();
  }

  // ==========================================================
  // SECRET PHRASE LISTENING
  // ==========================================================

  Future<void> _initializeKeywordSpotting() async {
    if (kIsWeb) {
      if (mounted) {
        setState(() {
          _keywordStatus = 'Keyword spotting requires Android/iOS';
        });
      }
      return;
    }

    final bool available = await _speechToText.initialize(
      onStatus: (status) {
        debugPrint('Speech status: $status');

        if (status == 'done') {
          _keywordListening = false;

          if (_shouldKeepKeywordListening &&
              !_emergencyService.sosActive &&
              !_countingDown) {
            Future.delayed(const Duration(milliseconds: 300), () {
              if (mounted &&
                  _shouldKeepKeywordListening &&
                  !_emergencyService.sosActive &&
                  !_countingDown &&
                  !_keywordListening) {
                _startKeywordListening();
              }
            });
          }
        }
      },
      onError: (error) {
        debugPrint('Speech error: $error');
        _keywordListening = false;

        if (mounted) {
          setState(() {
            _keywordStatus = 'Keyword detection temporarily unavailable';
          });
        }

        if (_shouldKeepKeywordListening &&
            !_emergencyService.sosActive &&
            !_countingDown) {
          Future.delayed(const Duration(seconds: 1), () {
            if (mounted &&
                _shouldKeepKeywordListening &&
                !_emergencyService.sosActive &&
                !_countingDown &&
                !_keywordListening) {
              _startKeywordListening();
            }
          });
        }
      },
    );

    if (!available) {
      if (mounted) {
        setState(() {
          _keywordStatus = 'Microphone permission needed';
        });
      }
      return;
    }

    await _startKeywordListening();
  }

  Future<void> _startKeywordListening() async {
    if (_emergencyService.sosActive || _countingDown) return;

    _shouldKeepKeywordListening = true;

    if (!_speechToText.isAvailable) {
      if (mounted) {
        setState(() {
          _keywordListening = false;
          _keywordStatus = 'Speech recognition unavailable';
        });
      }
      return;
    }

    if (_keywordListening) return;

    _keywordListening = true;

    try {
      await _speechToText.listen(
        listenOptions: SpeechListenOptions(
          listenMode: ListenMode.dictation,
          listenFor: const Duration(minutes: 10),
          pauseFor: const Duration(seconds: 3),
          partialResults: true,
          cancelOnError: false,
        ),
        onResult: (result) {
          final String text = result.recognizedWords.toLowerCase().trim();

          debugPrint('Heard: $text');

          if (text.contains(AppConfig.secretPhrase) ||
              text.contains('whisper field') ||
              (text.contains('whisper') && text.contains('shield'))) {
            _triggerSosCountdown(
              source: EmergencyTriggerSource.secretPhrase,
              seconds: 3,
            );
          }
        },
      );

      if (mounted) {
        setState(() {
          _keywordListening = true;
          _keywordStatus = 'Listening for "${AppConfig.secretPhrase}"';
        });
      }
    } catch (error) {
      debugPrint('Keyword listener error: $error');
      _keywordListening = false;

      if (mounted) {
        setState(() {
          _keywordStatus = 'Restarting keyword protection...';
        });
      }

      if (_shouldKeepKeywordListening &&
          !_emergencyService.sosActive &&
          !_countingDown) {
        Future.delayed(const Duration(seconds: 1), () {
          if (mounted &&
              _shouldKeepKeywordListening &&
              !_emergencyService.sosActive &&
              !_countingDown &&
              !_keywordListening) {
            _startKeywordListening();
          }
        });
      }
    }
  }

  Future<void> _stopKeywordListening() async {
    _shouldKeepKeywordListening = false;

    try {
      await _speechToText.stop();
    } catch (_) {}

    if (mounted) {
      setState(() {
        _keywordListening = false;
        _keywordStatus = 'Keyword protection paused';
      });
    }
  }

  // ==========================================================
  // UNIFIED SOS COUNTDOWN (ALL TRIGGER SOURCES CALL THIS)
  // ==========================================================

  Future<void> _triggerSosCountdown({
    required EmergencyTriggerSource source,
    required int seconds,
  }) async {
    if (_emergencyService.sosActive || _countingDown) return;

    await _stopKeywordListening();

    _countdownTimer?.cancel();

    setState(() {
      _countingDown = true;
      _countdown = seconds;
    });

    final completer = Completer<void>();

    _countdownTimer = Timer.periodic(
      const Duration(seconds: 1),
      (timer) {
        if (_countdown > 1) {
          if (mounted) {
            setState(() {
              _countdown--;
            });
          }
        } else {
          timer.cancel();
          if (!completer.isCompleted) {
            completer.complete();
          }
        }
      },
    );

    await completer.future;

    if (!mounted || !_countingDown) return;

    setState(() {
      _countingDown = false;
      _countdown = 5;
    });

    await _activateEmergencyMode(source: source);
  }

  Future<void> _cancelCountdown() async {
    _countdownTimer?.cancel();

    setState(() {
      _countingDown = false;
      _countdown = 5;
    });

    await _startKeywordListening();
  }

  // ==========================================================
  // ACTIVATE / END SOS VIA CENTRAL EMERGENCY SERVICE
  // ==========================================================

  Future<void> _activateEmergencyMode({
    required EmergencyTriggerSource source,
  }) async {
    try {
      await _stopKeywordListening();

      final incident = await _emergencyService.triggerSos(source: source);

      if (!mounted || incident == null) return;

      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => EmergencyScreen(
            emergencyService: _emergencyService,
            onEndSos: _endSos,
          ),
        ),
      );

      // If the emergency screen is dismissed directly, ensure clean shutdown.
      if (mounted && _emergencyService.sosActive) {
        await _endSos();
      }
    } catch (error) {
      debugPrint('SOS ERROR: $error');

      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Could not activate SOS: $error'),
        ),
      );

      await _startKeywordListening();
    }
  }

  Future<void> _endSos() async {
    await _emergencyService.endSos();

    if (!mounted) return;

    if (Navigator.canPop(context)) {
      Navigator.pop(context);
    }

    await _startKeywordListening();
  }

  Future<void> _callEmergencyServices() async {
    final launched = await _emergencyService.callEmergencyServices();
    if (!launched && mounted) {
      await _showDialerFallbackDialog(context);
    }
  }

  // ==========================================================
  // HOME UI
  // ==========================================================

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _emergencyService,
      builder: (context, _) {
        final sosActive = _emergencyService.sosActive;

        return Scaffold(
          backgroundColor: const Color(0xFFF8F7FC),
          appBar: AppBar(
            elevation: 0,
            backgroundColor: Colors.transparent,
            title: const Row(
              children: [
                Icon(
                  Icons.shield_rounded,
                  color: Color(0xFF7C4DFF),
                  size: 30,
                ),
                SizedBox(width: 10),
                Text(
                  'Whisper Shield',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ],
            ),
          ),
          body: SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [
                          Color(0xFF7C4DFF),
                          Color(0xFF9C6DFF),
                        ],
                      ),
                      borderRadius: BorderRadius.circular(24),
                    ),
                    child: const Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'You are protected.',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 26,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        SizedBox(height: 8),
                        Text(
                          'Whisper Shield is ready when you need it.',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 15,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),
                  _networkStatusCard(),
                  const SizedBox(height: 18),
                  _keywordStatusCard(),
                  const SizedBox(height: 25),
                  Center(
                    child: GestureDetector(
                      onTap: _countingDown || sosActive
                          ? null
                          : () => _triggerSosCountdown(
                                source: EmergencyTriggerSource.manualButton,
                                seconds: 5,
                              ),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 250),
                        width: 190,
                        height: 190,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: Colors.red,
                          boxShadow: [
                            BoxShadow(
                              color: Colors.red.withValues(alpha: 0.25),
                              blurRadius: 30,
                              spreadRadius: 8,
                            ),
                          ],
                        ),
                        child: Center(
                          child: _countingDown
                              ? Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Text(
                                      '$_countdown',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 58,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    const Text(
                                      'GET READY',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 13,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ],
                                )
                              : const Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      Icons.sos,
                                      color: Colors.white,
                                      size: 55,
                                    ),
                                    SizedBox(height: 8),
                                    Text(
                                      'SOS',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 24,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ],
                                ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  if (_countingDown)
                    Center(
                      child: OutlinedButton.icon(
                        onPressed: _cancelCountdown,
                        icon: const Icon(Icons.close),
                        label: const Text('CANCEL SOS'),
                      ),
                    ),
                  const SizedBox(height: 30),
                  _statusCard(),
                  const SizedBox(height: 18),
                  _sectionCard(
                    icon: Icons.contacts_rounded,
                    title: 'Emergency Contacts',
                    subtitle: _emergencyService.validTrustedContacts.isEmpty
                        ? 'Add and manage trusted contacts.'
                        : '${_emergencyService.validTrustedContacts.length} trusted contact(s) saved.',
                    onTap: () async {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const TrustedContactsScreen(),
                        ),
                      );
                      await _emergencyService.refreshTrustedContacts();
                    },
                  ),
                  const SizedBox(height: 14),
                  _sectionCard(
                    icon: Icons.settings_rounded,
                    title: 'Settings',
                    subtitle: 'Manage preferences.',
                    onTap: () {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Settings are not implemented yet.',
                          ),
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: 25),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _callEmergencyServices,
                      icon: const Icon(Icons.phone),
                      label: const Text('Call Emergency Services (112)'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Center(
                    child: Text(
                      AppConfig.policeIntegrationNote,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ==========================================================
  // NETWORK STATUS CARD
  // ==========================================================

  Widget _networkStatusCard() {
    final socketConnected = _emergencyService.socketConnected;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: socketConnected
              ? Colors.green.shade200
              : Colors.orange.shade200,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: socketConnected
                  ? Colors.green.shade50
                  : Colors.orange.shade50,
              shape: BoxShape.circle,
            ),
            child: Icon(
              socketConnected ? Icons.cloud_done : Icons.cloud_off,
              color: socketConnected ? Colors.green : Colors.orange,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Real-Time Network',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 16,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  _emergencyService.socketStatus,
                  style: TextStyle(
                    color: Colors.grey.shade600,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
          Icon(
            socketConnected ? Icons.check_circle : Icons.warning,
            color: socketConnected ? Colors.green : Colors.orange,
          ),
        ],
      ),
    );
  }

  // ==========================================================
  // KEYWORD STATUS CARD
  // ==========================================================

  Widget _keywordStatusCard() {
    final active = _keywordListening;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: active ? Colors.green.shade200 : Colors.orange.shade200,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: active ? Colors.green.shade50 : Colors.orange.shade50,
              shape: BoxShape.circle,
            ),
            child: Icon(
              active ? Icons.graphic_eq : Icons.mic_off,
              color: active ? Colors.green : Colors.orange,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Secret Phrase Protection',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 16,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  _keywordStatus,
                  style: TextStyle(
                    color: Colors.grey.shade600,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
          if (active) const Icon(Icons.check_circle, color: Colors.green),
        ],
      ),
    );
  }

  // ==========================================================
  // SOS STATUS CARD
  // ==========================================================

  Widget _statusCard() {
    final sosActive = _emergencyService.sosActive;
    final isRecording = _emergencyService.isRecording;
    final hasPendingAudio = _emergencyService.hasPendingAudioUploads;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: sosActive ? Colors.red.shade200 : Colors.green.shade200,
        ),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                width: 50,
                height: 50,
                decoration: BoxDecoration(
                  color: sosActive ? Colors.red.shade50 : Colors.green.shade50,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  sosActive
                      ? Icons.warning_rounded
                      : Icons.verified_user_rounded,
                  color: sosActive ? Colors.red : Colors.green,
                ),
              ),
              const SizedBox(width: 15),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      sosActive
                          ? 'Emergency Mode Active'
                          : 'Protection Active',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      sosActive
                          ? (isRecording
                              ? 'Emergency recording is active.'
                              : 'Emergency mode is active; recording is unavailable.')
                          : 'Whisper Shield is ready for emergencies.',
                      style: TextStyle(color: Colors.grey.shade600),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (sosActive || hasPendingAudio) ...[
            const SizedBox(height: 18),
            if (sosActive) ...[
              _miniStatus(
                'Backend',
                _emergencyService.backendStatus,
                _emergencyService.alertSentToBackend,
              ),
              const SizedBox(height: 8),
            ],
            _miniStatus(
              'Audio',
              _emergencyService.audioUploadStatus,
              _emergencyService.audioUploaded && !hasPendingAudio,
            ),
            if (!sosActive && hasPendingAudio) ...[
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _emergencyService.audioUploading
                      ? null
                      : _emergencyService.retryPendingAudioUploads,
                  icon: const Icon(Icons.cloud_upload),
                  label: Text(
                    _emergencyService.audioUploading
                        ? 'Uploading queued audio...'
                        : 'Retry queued audio (${_emergencyService.pendingAudioUploadCount})',
                  ),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _miniStatus(
    String title,
    String status,
    bool success,
  ) {
    return Row(
      children: [
        Icon(
          success ? Icons.check_circle : Icons.info_outline,
          size: 18,
          color: success ? Colors.green : Colors.orange,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            '$title: $status',
            style: TextStyle(
              fontSize: 12,
              color: Colors.grey.shade700,
            ),
          ),
        ),
      ],
    );
  }

  // ==========================================================
  // SECTION CARD
  // ==========================================================

  Widget _sectionCard({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: const Color(0xFFF0EBFF),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(
                icon,
                color: const Color(0xFF7C4DFF),
              ),
            ),
            const SizedBox(width: 15),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: TextStyle(
                      color: Colors.grey.shade600,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right, color: Colors.grey),
          ],
        ),
      ),
    );
  }
}

// ============================================================
// EMERGENCY SCREEN (LIVE UPDATES FROM EMERGENCY SERVICE)
// ============================================================

class EmergencyScreen extends StatelessWidget {
  final EmergencyService emergencyService;
  final Future<void> Function() onEndSos;

  const EmergencyScreen({
    super.key,
    required this.emergencyService,
    required this.onEndSos,
  });

  Widget _statusTile({
    required IconData icon,
    required String title,
    required String status,
    required bool active,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: active
              ? Colors.green.withValues(alpha: 0.4)
              : Colors.white12,
        ),
      ),
      child: Row(
        children: [
          Icon(
            icon,
            color: active ? Colors.greenAccent : Colors.white54,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  status,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 13,
                  ),
                ),
              ],
            ),
          ),
          Icon(
            active ? Icons.check_circle : Icons.info_outline,
            color: active ? Colors.greenAccent : Colors.white38,
            size: 20,
          ),
        ],
      ),
    );
  }

  Widget _detailRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 90,
            child: Text(
              label,
              style: const TextStyle(
                color: Colors.white60,
                fontSize: 13,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: ListenableBuilder(
        listenable: emergencyService,
        builder: (context, _) {
          final incident = emergencyService.currentIncident;
          final location = emergencyService.currentLocation;
          final hasLocation = location != null;
          final triggeredByKeyword =
              incident?.triggerSource == EmergencyTriggerSource.secretPhrase;
          final contacts = emergencyService.validTrustedContacts;
          final recordingPath = emergencyService.recordingPath;
          final isRecording = emergencyService.isRecording;
          final audioUploading = emergencyService.audioUploading;
          final audioUploaded = emergencyService.audioUploaded;
          final hasPendingAudio = emergencyService.hasPendingAudioUploads;

          return Scaffold(
            backgroundColor: const Color(0xFF160909),
            body: SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  children: [
                    const SizedBox(height: 25),
                    const Icon(
                      Icons.warning_rounded,
                      color: Colors.red,
                      size: 65,
                    ),
                    const SizedBox(height: 15),
                    const Text(
                      'EMERGENCY MODE',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 27,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      triggeredByKeyword
                          ? 'Activated by secret phrase'
                          : 'Activated manually',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: 25),
                    if (triggeredByKeyword) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.red.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: Colors.red.withValues(alpha: 0.35),
                          ),
                        ),
                        child: const Row(
                          children: [
                            Icon(
                              Icons.record_voice_over,
                              color: Colors.redAccent,
                            ),
                            SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                'Secret phrase detected: "${AppConfig.secretPhrase}"',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 15),
                    ],
                    _statusTile(
                      icon: Icons.location_on,
                      title: 'GPS Location',
                      status: hasLocation
                          ? emergencyService.liveLocationStatus
                          : 'Location unavailable',
                      active: hasLocation,
                    ),
                    const SizedBox(height: 15),
                    _statusTile(
                      icon: Icons.mic,
                      title: 'Emergency Audio',
                      status: isRecording
                          ? 'Recording active (.m4a saved locally)'
                          : 'Recording stopped or unavailable',
                      active: isRecording,
                    ),
                    const SizedBox(height: 15),
                    _statusTile(
                      icon: Icons.cloud_done,
                      title: 'Backend Alert',
                      status: emergencyService.backendStatus,
                      active: emergencyService.alertSentToBackend,
                    ),
                    const SizedBox(height: 15),
                    _statusTile(
                      icon: Icons.cloud_upload,
                      title: 'Cloud Audio',
                      status: audioUploading
                          ? 'Uploading...'
                          : audioUploaded
                              ? 'Uploaded'
                              : emergencyService.audioUploadStatus,
                      active: audioUploaded,
                    ),
                    const SizedBox(height: 15),
                    _statusTile(
                      icon: Icons.wifi,
                      title: 'Real-Time Network',
                      status: emergencyService.socketConnected
                          ? 'Socket.IO connected'
                          : 'Socket.IO disconnected',
                      active: emergencyService.socketConnected,
                    ),
                    const SizedBox(height: 15),
                    _statusTile(
                      icon: Icons.contacts,
                      title: 'Trusted Contacts',
                      status: contacts.isEmpty
                          ? 'No valid trusted contacts saved'
                          : '${contacts.length} valid contact(s) ready: '
                              '${contacts.map((c) => c.name).join(', ')}',
                      active: contacts.isNotEmpty,
                    ),
                    const SizedBox(height: 15),
                    _statusTile(
                      icon: Icons.data_object_rounded,
                      title: 'Incident Record',
                      status: incident != null
                          ? '${incident.incidentId} (${incident.status.value})'
                          : 'Not prepared',
                      active: incident != null,
                    ),
                    const SizedBox(height: 20),
                    if (hasLocation)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Captured GPS Data',
                              style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 16,
                              ),
                            ),
                            const SizedBox(height: 12),
                            _detailRow(
                              'Latitude',
                              location.latitude.toStringAsFixed(6),
                            ),
                            _detailRow(
                              'Longitude',
                              location.longitude.toStringAsFixed(6),
                            ),
                            _detailRow(
                              'Accuracy',
                              '${location.accuracy.toStringAsFixed(1)} m',
                            ),
                            _detailRow(
                              'Updates',
                              '${incident?.locationUpdateCount ?? 0}',
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 30),
                    SizedBox(
                      width: double.infinity,
                      height: 55,
                      child: OutlinedButton.icon(
                        onPressed: () async {
                          final shared =
                              await emergencyService.shareCapturedLocation();
                          if (!shared && context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Location is currently unavailable. Please check GPS permissions.',
                                ),
                              ),
                            );
                          }
                        },
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.white,
                          side: const BorderSide(color: Colors.white38),
                        ),
                        icon: const Icon(Icons.share_location),
                        label: const Text('SHARE CAPTURED LOCATION'),
                      ),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      height: 55,
                      child: ElevatedButton.icon(
                        onPressed: () async {
                          final result =
                              await emergencyService.alertAllTrustedContacts();
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(result.message)),
                          );
                        },
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.orange.shade800,
                          foregroundColor: Colors.white,
                        ),
                        icon: const Icon(Icons.sms),
                        label: Text(
                          contacts.isEmpty
                              ? 'MESSAGE TRUSTED CONTACTS'
                              : 'MESSAGE ALL CONTACTS (${contacts.length})',
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'SMS FIRST: Opens your SMS composer with all valid contacts — press Send manually (no automatic background SMS).',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.white54,
                        fontSize: 11,
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      height: 50,
                      child: OutlinedButton.icon(
                        onPressed: contacts.isEmpty
                            ? null
                            : () async {
                                TrustedContact? target;
                                if (contacts.length == 1) {
                                  target = contacts.first;
                                } else {
                                  target = await showDialog<TrustedContact>(
                                    context: context,
                                    builder: (dialogContext) => SimpleDialog(
                                      title: const Text(
                                        'Choose contact for WhatsApp',
                                      ),
                                      children: [
                                        for (final c in contacts)
                                          SimpleDialogOption(
                                            onPressed: () =>
                                                Navigator.pop(dialogContext, c),
                                            child: Text(
                                              '${c.name} (${c.whatsAppPhone})',
                                            ),
                                          ),
                                      ],
                                    ),
                                  );
                                }
                                if (target == null) return;
                                final result = await emergencyService
                                    .openWhatsAppForContact(target);
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text(result.message)),
                                );
                              },
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.greenAccent,
                          side: const BorderSide(color: Colors.greenAccent),
                        ),
                        icon: const Icon(Icons.chat),
                        label: const Text('WHATSAPP (OPTIONAL)'),
                      ),
                    ),
                    const SizedBox(height: 12),
                    if ((recordingPath != null || hasPendingAudio) &&
                        !isRecording &&
                        !audioUploaded)
                      SizedBox(
                        width: double.infinity,
                        height: 55,
                        child: OutlinedButton.icon(
                          onPressed: audioUploading
                              ? null
                              : emergencyService.retryPendingAudioUploads,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.white,
                            side: const BorderSide(color: Colors.white38),
                          ),
                          icon: audioUploading
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.cloud_upload),
                          label: Text(
                            audioUploading
                                ? 'UPLOADING AUDIO...'
                                : hasPendingAudio
                                    ? 'RETRY AUDIO UPLOAD'
                                    : 'UPLOAD AUDIO',
                          ),
                        ),
                      ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      height: 55,
                      child: ElevatedButton.icon(
                        onPressed: () async {
                          final launched =
                              await emergencyService.callEmergencyServices();
                          if (!launched && context.mounted) {
                            await _showDialerFallbackDialog(context);
                          }
                        },
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.red,
                          foregroundColor: Colors.white,
                        ),
                        icon: const Icon(Icons.phone),
                        label: const Text('CALL 112'),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      emergencyService.policeIntegrationNote,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 11,
                      ),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      height: 60,
                      child: ElevatedButton.icon(
                        onPressed: onEndSos,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.red.shade900,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18),
                          ),
                        ),
                        icon: const Icon(Icons.stop_circle),
                        label: const Text(
                          'END SOS',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 17,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 15),
                    const Text(
                      'Ending SOS stops live location and recording, queues audio upload, and resumes keyword protection.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.white54,
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 15),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Fallback dialog shown if the device dialer cannot be opened automatically.
Future<void> _showDialerFallbackDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.phone, color: Colors.red),
          SizedBox(width: 8),
          Text('Dial 112 Manually'),
        ],
      ),
      content: const Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Could not open the phone dialer automatically.'),
          SizedBox(height: 12),
          SelectableText(
            '112',
            style: TextStyle(
              fontSize: 32,
              fontWeight: FontWeight.bold,
              letterSpacing: 2,
              color: Colors.red,
            ),
          ),
          SizedBox(height: 8),
          Text(
            'Tap Copy below and paste into your Phone app to call emergency services.',
            style: TextStyle(fontSize: 13),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext),
          child: const Text('Close'),
        ),
        FilledButton.icon(
          onPressed: () async {
            await Clipboard.setData(const ClipboardData(text: '112'));
            if (!dialogContext.mounted) return;
            Navigator.pop(dialogContext);
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('112 copied to clipboard.')),
            );
          },
          icon: const Icon(Icons.copy),
          label: const Text('Copy 112'),
        ),
      ],
    ),
  );
}
