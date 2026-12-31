import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:socket_io_client/socket_io_client.dart' as socket_io_client;
import 'package:url_launcher/url_launcher.dart';

import '../app_config.dart';
import '../models/emergency_incident.dart';
import 'audio_upload_service.dart';
import 'trusted_contacts_store.dart';

/// Result of attempting to open an alert message for all valid trusted contacts.
class TrustedContactAlertResult {
  final bool opened;
  final int contactCount;
  final String message;

  const TrustedContactAlertResult({
    required this.opened,
    required this.contactCount,
    required this.message,
  });
}

/// Central Phase 1 Emergency Core Engine.
///
/// Manual SOS button, secret phrase voice trigger, and future gestures MUST all
/// call [triggerSos] on this service. No duplicate SOS logic should live in UI widgets.
class EmergencyService extends ChangeNotifier {
  static const String _currentIncidentKey = 'whisper_shield_current_incident';
  static const String _incidentHistoryKey = 'whisper_shield_incidents';
  static const int _maxStoredIncidents = 50;

  static final EmergencyService instance = EmergencyService();

  final TrustedContactsStore _contactsStore;
  final AudioUploadQueue _audioUploadQueue;
  final AudioRecorder _audioRecorder = AudioRecorder();
  final Random _random = Random();

  socket_io_client.Socket? _socket;

  // Foreground location stream (survives screen lock / app backgrounding while
  // SOS is ACTIVE). Replaces the old Timer.periodic loop.
  StreamSubscription<Position>? _liveLocationSubscription;
  bool _liveLocationActive = false;

  bool _initialized = false;
  bool _sosActive = false;
  bool _isStartingSos = false;
  bool _isRecording = false;
  bool _socketConnected = false;
  bool _alertSentToBackend = false;
  bool _audioUploading = false;
  bool _audioUploaded = false;

  String _socketStatus = 'Connecting to emergency network...';
  String _backendStatus = 'Backend not contacted';
  String _audioUploadStatus = 'Audio not uploaded';
  String _liveLocationStatus = 'Live location idle';

  EmergencyIncident? _currentIncident;
  List<TrustedContact> _trustedContacts = [];

  EmergencyService({
    TrustedContactsStore? contactsStore,
    AudioUploadQueue? audioUploadQueue,
  })  : _contactsStore = contactsStore ?? const TrustedContactsStore(),
        _audioUploadQueue = audioUploadQueue ?? AudioUploadQueue();

  // ---------------------------------------------------------------------------
  // PUBLIC READ-ONLY STATE
  // ---------------------------------------------------------------------------

  bool get sosActive => _sosActive;
  bool get isRecording => _isRecording;
  bool get socketConnected => _socketConnected;
  bool get alertSentToBackend => _alertSentToBackend;
  bool get audioUploading => _audioUploading;
  bool get audioUploaded => _audioUploaded;
  bool get hasPendingAudioUploads => _audioUploadQueue.pendingCount > 0;
  int get pendingAudioUploadCount => _audioUploadQueue.pendingCount;

  String get socketStatus => _socketStatus;
  String get backendStatus => _backendStatus;
  String get audioUploadStatus => _audioUploadStatus;
  String get liveLocationStatus => _liveLocationStatus;

  EmergencyIncident? get currentIncident => _currentIncident;
  String? get recordingPath => _currentIncident?.audioPath;
  IncidentLocation? get currentLocation => _currentIncident?.bestLocation;
  List<TrustedContact> get trustedContacts =>
      List.unmodifiable(_trustedContacts);
  List<TrustedContact> get validTrustedContacts =>
      _trustedContacts.where((c) => c.hasValidPhone).toList();

  /// Exposed constant documenting official police escalation requirement.
  String get policeIntegrationNote => AppConfig.policeIntegrationNote;

  // ---------------------------------------------------------------------------
  // INITIALIZATION
  // ---------------------------------------------------------------------------

  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    await _audioUploadQueue.load();
    await refreshTrustedContacts();
    await _loadLastIncident();
    _initializeSocket();

    if (_audioUploadQueue.pendingCount > 0) {
      _audioUploadStatus =
          '${_audioUploadQueue.pendingCount} recording(s) queued for retry';
      notifyListeners();
    }
  }

  Future<void> refreshTrustedContacts() async {
    try {
      _trustedContacts = await _contactsStore.loadContacts();
      notifyListeners();
    } catch (error) {
      debugPrint('Could not load trusted contacts: $error');
    }
  }

  // ---------------------------------------------------------------------------
  // SOCKET.IO CONNECTION
  // ---------------------------------------------------------------------------

  void _initializeSocket() {
    if (_socket != null) return;

    try {
      debugPrint('Initializing Socket.IO...');
      debugPrint('Backend URL: ${AppConfig.backendUrl}');

      _socket = socket_io_client.io(
        AppConfig.backendUrl,
        socket_io_client.OptionBuilder()
            .setTransports(['websocket'])
            .disableAutoConnect()
            .enableReconnection()
            .setReconnectionAttempts(10)
            .setReconnectionDelay(1000)
            .setReconnectionDelayMax(5000)
            .build(),
      );

      _socket!.onConnect((_) {
        debugPrint('REAL-TIME NETWORK CONNECTED (id: ${_socket?.id})');
        _socketConnected = true;
        _socketStatus = 'Real-time emergency network connected';
        notifyListeners();

        // Automatically retry queued offline audio uploads on connect/reconnect.
        if (_audioUploadQueue.pendingCount > 0) {
          unawaited(retryPendingAudioUploads());
        }
      });

      _socket!.onConnectError((error) {
        debugPrint('SOCKET CONNECTION ERROR: $error');
        _socketConnected = false;
        _socketStatus = 'Unable to connect to emergency network';
        notifyListeners();
      });

      _socket!.onError((error) {
        debugPrint('SOCKET ERROR: $error');
      });

      _socket!.onDisconnect((reason) {
        debugPrint('SOCKET DISCONNECTED: $reason');
        _socketConnected = false;
        _socketStatus = 'Real-time network disconnected';
        notifyListeners();
      });

      _socket!.io.on('reconnect_attempt', (attempt) {
        debugPrint('Socket reconnection attempt: $attempt');
        _socketConnected = false;
        _socketStatus = 'Reconnecting to emergency network...';
        notifyListeners();
      });

      _socket!.on('sos-alert', (data) {
        debugPrint('SOS broadcast received: $data');
      });

      _socket!.on('sos-location-update', (data) {
        debugPrint('Live location broadcast received: $data');
      });

      _socket!.connect();
    } catch (error, stackTrace) {
      debugPrint('SOCKET INITIALIZATION ERROR: $error');
      debugPrintStack(stackTrace: stackTrace);
      _socketConnected = false;
      _socketStatus = 'Real-time network unavailable';
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // CENTRAL SOS START (SINGLE ENTRY POINT)
  // ---------------------------------------------------------------------------

  /// Starts an emergency incident from ANY trigger source (manual button,
  /// secret phrase voice trigger, or future gesture).
  Future<EmergencyIncident?> triggerSos({
    required EmergencyTriggerSource source,
  }) async {
    if (_sosActive || _isStartingSos) {
      return _currentIncident;
    }

    _isStartingSos = true;

    try {
      await initialize();
      await refreshTrustedContacts();

      final now = DateTime.now().toUtc();
      final incidentId = _generateIncidentId(now);
      final initialLocation = await _getCurrentLocation();

      var incident = EmergencyIncident(
        incidentId: incidentId,
        triggerSource: source,
        startedAt: now,
        status: IncidentStatus.active,
        initialLocation: initialLocation,
        lastLocation: initialLocation,
        locationUpdateCount: initialLocation == null ? 0 : 1,
      );

      // Persist ACTIVE incident locally BEFORE any network call.
      _currentIncident = incident;
      _sosActive = true;
      _alertSentToBackend = false;
      _audioUploaded = false;
      _audioUploading = false;
      _backendStatus = 'Preparing emergency alert...';
      _audioUploadStatus = 'Recording locally (uploads when SOS ends)';
      _liveLocationStatus = initialLocation == null
          ? 'Waiting for GPS (updates every 30s)...'
          : 'Initial GPS captured (updates every 30s)';
      await _saveIncident(incident);
      notifyListeners();

      // Start local .m4a emergency recording (kept safely on disk).
      try {
        final audioPath = await _startEmergencyRecording(incidentId);
        _isRecording = true;
        incident = incident.copyWith(audioPath: audioPath);
        _currentIncident = incident;
        await _saveIncident(incident);
        notifyListeners();
      } catch (error) {
        _isRecording = false;
        _audioUploadStatus = 'Microphone unavailable';
        debugPrint('Recording failed: $error');
        notifyListeners();
      }

      // Send SOS alert to Node backend with incidentId + location + timestamp.
      final alertId = await _sendAlertToBackend(incident);
      if (alertId != null) {
        incident = incident.copyWith(backendAlertId: alertId);
        _currentIncident = incident;
        await _saveIncident(incident);
      }

      // Start 30-second live location tracking while SOS is ACTIVE.
      // Runs as an Android foreground service so it keeps updating when the
      // screen is locked / the app is backgrounded.
      unawaited(_startLiveLocationUpdates());

      notifyListeners();
      return _currentIncident;
    } catch (error, stackTrace) {
      debugPrint('SOS START ERROR: $error');
      debugPrintStack(stackTrace: stackTrace);

      _stopLiveLocationUpdates();
      if (_isRecording) {
        try {
          await _audioRecorder.stop();
        } catch (_) {}
      }

      _isRecording = false;
      _sosActive = false;
      notifyListeners();
      rethrow;
    } finally {
      _isStartingSos = false;
    }
  }

  // ---------------------------------------------------------------------------
  // CENTRAL SOS END
  // ---------------------------------------------------------------------------

  Future<void> endSos() async {
    if (!_sosActive && !_isRecording) return;

    _stopLiveLocationUpdates();

    String? stoppedPath;
    try {
      if (_isRecording) {
        stoppedPath = await _audioRecorder.stop();
      }
    } catch (error) {
      debugPrint('Could not stop recording: $error');
    }

    _sosActive = false;
    _isRecording = false;
    _liveLocationStatus = 'Live location stopped';

    var incident = _currentIncident;
    if (incident != null) {
      incident = incident.copyWith(
        status: IncidentStatus.ended,
        endedAt: DateTime.now().toUtc(),
        audioPath: stoppedPath ?? incident.audioPath,
      );
      _currentIncident = incident;
      await _saveIncident(incident);

      if (_socketConnected && _socket != null) {
        _socket!.emit('sos-ended', {
          'incidentId': incident.incidentId,
          'alertId': incident.backendAlertId,
          'timestamp': DateTime.now().toUtc().toIso8601String(),
        });
      }
    }

    notifyListeners();

    // Hybrid audio: enqueue local .m4a and try upload right away.
    // Local file is NOT deleted until upload succeeds.
    final path = incident?.audioPath;
    if (incident != null && path != null && path.isNotEmpty) {
      await _audioUploadQueue.enqueue(
        incidentId: incident.incidentId,
        alertId: incident.backendAlertId,
        filePath: path,
        recordedAt: incident.startedAt,
      );
      await retryPendingAudioUploads();
    }
  }

  // ---------------------------------------------------------------------------
  // 30-SECOND LIVE LOCATION TRACKING
  // ---------------------------------------------------------------------------

  /// Starts a foreground location stream that keeps delivering GPS updates
  /// every 30 seconds while SOS is ACTIVE — even when the screen is locked or
  /// the app is backgrounded. On Android the stream runs inside a foreground
  /// service (provided by geolocator) with a persistent notification.
  Future<void> _startLiveLocationUpdates() async {
    // Prevent duplicate streams if SOS is already active.
    if (_liveLocationActive) return;
    _stopLiveLocationUpdates();

    _liveLocationActive = true;
    _liveLocationStatus = 'Starting live location (background)...';
    notifyListeners();

    // Android 13+ needs POST_NOTIFICATIONS to show the foreground-service
    // notification. Never block SOS if the user denies it.
    await _requestNotificationPermission();

    final permission = await _ensureLocationPermission();
    if (permission == null) {
      _liveLocationActive = false;
      _liveLocationStatus = 'Live GPS unavailable (permission missing)';
      notifyListeners();
      return;
    }

    // SOS may have been stopped while we awaited permissions.
    if (!_sosActive || !_liveLocationActive) return;

    try {
      final locationSettings = Platform.isAndroid
          ? AndroidSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 0,
              intervalDuration: AppConfig.liveLocationInterval,
              foregroundNotificationConfig:
                  const ForegroundNotificationConfig(
                notificationTitle: 'Whisper Shield SOS Active',
                notificationText:
                    'Sharing your live location with your emergency contacts',
                notificationIcon: AndroidResource(
                  name: 'ic_launcher',
                  defType: 'mipmap',
                ),
                enableWakeLock: true,
                setOngoing: true,
              ),
            )
          : const LocationSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 0,
            );

      _liveLocationSubscription = Geolocator.getPositionStream(
        locationSettings: locationSettings,
      ).listen(
        _onLivePosition,
        onError: (Object error) {
          debugPrint('Live location stream error: $error');
          _liveLocationStatus = 'Live GPS error (retrying automatically)';
          notifyListeners();
        },
        cancelOnError: false,
      );

      _liveLocationStatus = 'Live location active (foreground service)';
      notifyListeners();
    } catch (error) {
      debugPrint('Failed to start live location stream: $error');
      _liveLocationActive = false;
      _liveLocationStatus = 'Live GPS unavailable';
      notifyListeners();
    }
  }

  void _stopLiveLocationUpdates() {
    final subscription = _liveLocationSubscription;
    _liveLocationSubscription = null;
    _liveLocationActive = false;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
  }

  void _onLivePosition(Position position) {
    unawaited(_sendLiveLocationUpdate(position));
  }

  /// Sends one live location update for the active incident. Failures are
  /// logged and swallowed so the stream (and SOS) keep running.
  Future<void> _sendLiveLocationUpdate(Position position) async {
    if (!_sosActive) {
      _stopLiveLocationUpdates();
      return;
    }

    final incident = _currentIncident;
    if (incident == null) return;

    final location = _toIncidentLocation(position);

    final updatedCount = incident.locationUpdateCount + 1;
    final updatedIncident = incident.copyWith(
      lastLocation: location,
      locationUpdateCount: updatedCount,
    );
    _currentIncident = updatedIncident;
    await _saveIncident(updatedIncident);

    final payload = {
      'incidentId': updatedIncident.incidentId,
      'alertId': updatedIncident.backendAlertId,
      'lat': location.latitude,
      'lng': location.longitude,
      'accuracy': location.accuracy,
      'timestamp': location.timestamp.toUtc().toIso8601String(),
    };

    // POST every tick to /api/location/update. The backend stores it and
    // broadcasts over Socket.IO to the /track/:incidentId viewers.
    // No-network is handled gracefully: the tick is skipped and SOS continues.
    try {
      final response = await http
          .post(
            Uri.parse(AppConfig.locationUpdateEndpoint),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode >= 200 && response.statusCode < 300) {
        _liveLocationStatus = 'Live update #$updatedCount sent';
      } else {
        _liveLocationStatus =
            'Saved locally (backend HTTP ${response.statusCode})';
      }
    } catch (error) {
      debugPrint('Live location POST error: $error');
      _liveLocationStatus = 'Offline — update #$updatedCount saved locally';
    }

    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // BACKEND SOS ALERT
  // ---------------------------------------------------------------------------

  Future<int?> _sendAlertToBackend(EmergencyIncident incident) async {
    try {
      _backendStatus = 'Sending emergency alert...';
      _alertSentToBackend = false;
      notifyListeners();

      final response = await http
          .post(
            Uri.parse(AppConfig.triggerEndpoint),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'incidentId': incident.incidentId,
              'triggerType': incident.triggerSource.apiValue,
              'location': incident.initialLocation?.toApiJson(),
              'isOffline': false,
              'timestamp': incident.startedAt.toUtc().toIso8601String(),
              'socketConnected': _socketConnected,
            }),
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode == 200) {
        int? alertId;
        try {
          final data = jsonDecode(response.body);
          if (data is Map && data['alertId'] != null) {
            alertId = int.tryParse(data['alertId'].toString());
          }
        } catch (error) {
          debugPrint('Could not parse alertId: $error');
        }

        _alertSentToBackend = alertId != null;
        _backendStatus = alertId != null
            ? 'Emergency alert sent (ID: $alertId)'
            : 'Alert response missing alert ID';
        notifyListeners();
        return alertId;
      }

      _backendStatus = 'Backend returned HTTP ${response.statusCode}';
      notifyListeners();
      return null;
    } catch (error) {
      debugPrint('Backend trigger error: $error');
      _alertSentToBackend = false;
      _backendStatus = 'Backend unavailable — local SOS continues';
      notifyListeners();
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // HYBRID AUDIO UPLOAD + RETRY QUEUE
  // ---------------------------------------------------------------------------

  Future<void> retryPendingAudioUploads() async {
    if (_audioUploadQueue.pendingCount == 0 && _currentIncident != null) {
      final current = _currentIncident!;
      if (!current.audioUploaded &&
          current.audioPath != null &&
          current.audioPath!.isNotEmpty &&
          !_isRecording) {
        await _audioUploadQueue.enqueue(
          incidentId: current.incidentId,
          alertId: current.backendAlertId,
          filePath: current.audioPath!,
          recordedAt: current.startedAt,
        );
      }
    }

    if (_audioUploadQueue.pendingCount == 0) {
      return;
    }

    _audioUploading = true;
    _audioUploadStatus =
        'Uploading ${_audioUploadQueue.pendingCount} queued recording(s)...';
    notifyListeners();

    final result = await _audioUploadQueue.processQueue();
    _audioUploading = false;

    final current = _currentIncident;
    if (current != null &&
        result.uploadedIncidentIds.contains(current.incidentId)) {
      _currentIncident = current.copyWith(audioUploaded: true);
      _audioUploaded = true;
      await _saveIncident(_currentIncident!);
    }

    if (result.remaining == 0 && result.succeeded > 0) {
      _audioUploadStatus = 'Audio uploaded successfully';
    } else if (result.remaining > 0) {
      _audioUploadStatus =
          'Kept locally — ${result.remaining} recording(s) queued for retry';
    } else {
      _audioUploadStatus = 'No pending audio files to upload';
    }

    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // TRUSTED CONTACT ALERTS (ALL VALID CONTACTS — SMS/SHARE INTENT ONLY)
  // ---------------------------------------------------------------------------

  String _buildSosMessage({IncidentLocation? location}) {
    final incidentId = _currentIncident?.incidentId ?? 'N/A';
    final loc = location ?? currentLocation;
    final trackingUrl = '${AppConfig.backendUrl}/track/$incidentId';

    if (loc != null) {
      return 'SOS ALERT ($incidentId): I may need help. Please contact me '
          'immediately. My current location: ${loc.googleMapsUrl}\n'
          'Live tracking: $trackingUrl';
    }

    return 'SOS ALERT ($incidentId): I may need help. Please contact me '
        'immediately. GPS location is currently unavailable.\n'
        'Live tracking: $trackingUrl';
  }

  /// Opens the device SMS composer FIRST, pre-addressed to ALL valid trusted
  /// contacts with the SOS message + Google Maps link.
  /// Never triggers WhatsApp automatically and never sends background SMS —
  /// the user taps Send in their SMS app.
  Future<TrustedContactAlertResult> alertAllTrustedContacts() async {
    await refreshTrustedContacts();
    final recipients = validTrustedContacts;

    if (recipients.isEmpty) {
      return const TrustedContactAlertResult(
        opened: false,
        contactCount: 0,
        message: 'Please add at least one valid trusted contact first.',
      );
    }

    final body = _buildSosMessage();
    final normalizedList = recipients.map((c) => c.smsPhone).toList();
    final phones = normalizedList.join(',');

    debugPrint(
      'SOS SMS recipients (raw -> normalized): '
      '${recipients.map((c) => '${c.name}: ${c.phone} -> ${c.smsPhone}').join(', ')}',
    );

    // Step 1: Prefer Android native ACTION_SENDTO (smsto:) so it opens the
    // SMS composer directly and never gets hijacked by WhatsApp/Share.
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final opened = await _dialerChannel.invokeMethod<bool>(
          'openSms',
          {
            'recipients': phones,
            'body': body,
          },
        );
        debugPrint('SOS SMS native ACTION_SENDTO returned: $opened');
        if (opened == true) {
          return TrustedContactAlertResult(
            opened: true,
            contactCount: recipients.length,
            message:
                'SMS composer opened for ${recipients.length} contact(s). '
                'Please tap Send (no automatic background SMS).',
          );
        }
      } catch (error, stackTrace) {
        debugPrint('SOS SMS native ACTION_SENDTO error: $error');
        debugPrintStack(stackTrace: stackTrace);
      }
    }

    // Step 2: Cross-platform sms: URI fallback.
    final smsUri = Uri(
      scheme: 'sms',
      path: phones,
      queryParameters: {'body': body},
    );
    debugPrint('SOS SMS launchUrl URI: $smsUri');

    try {
      final opened = await launchUrl(
        smsUri,
        mode: LaunchMode.externalApplication,
      );
      debugPrint('SOS SMS launchUrl returned: $opened');
      if (opened) {
        return TrustedContactAlertResult(
          opened: true,
          contactCount: recipients.length,
          message:
              'SMS app opened for ${recipients.length} contact(s). '
              'Please tap Send (no automatic background SMS).',
        );
      }
    } catch (error) {
      debugPrint('Could not open SMS app for all contacts: $error');
    }

    // Step 3: Last-resort share sheet fallback.
    try {
      final contactSummary =
          recipients.map((c) => '${c.name} (${c.smsPhone})').join(', ');
      await SharePlus.instance.share(
        ShareParams(
          text: '$body\n\nSend to trusted contacts: $contactSummary',
          subject: 'Whisper Shield SOS — Emergency Alert',
        ),
      );
      return TrustedContactAlertResult(
        opened: true,
        contactCount: recipients.length,
        message:
            'SMS app unavailable — share menu opened for '
            '${recipients.length} contact(s).',
      );
    } catch (error) {
      debugPrint('Share fallback failed: $error');
      return const TrustedContactAlertResult(
        opened: false,
        contactCount: 0,
        message: 'Unable to open SMS or sharing app.',
      );
    }
  }

  /// Optional WhatsApp helper (never called automatically during SOS).
  /// Strictly normalizes Indian phone numbers to `919XXXXXXXXX` for `wa.me`.
  Future<TrustedContactAlertResult> openWhatsAppForContact(
    TrustedContact contact,
  ) async {
    final normalized = normalizePhoneNumber(contact.phone);
    if (normalized.length < 10 || normalized.length > 15) {
      debugPrint(
        'WHATSAPP invalid phone for ${contact.name}: '
        'raw="${contact.phone}", normalized="$normalized"',
      );
      return TrustedContactAlertResult(
        opened: false,
        contactCount: 0,
        message: 'Invalid phone number for ${contact.name}.',
      );
    }

    final body = _buildSosMessage();
    final encodedBody = Uri.encodeComponent(body);
    final waUrl = 'https://wa.me/$normalized?text=$encodedBody';

    // Exact log requested for debugging `wa.me` number formatting.
    debugPrint('WHATSAPP target contact: ${contact.name}');
    debugPrint('WHATSAPP raw phone: "${contact.phone}"');
    debugPrint('WHATSAPP normalized number sent to wa.me: "$normalized"');
    debugPrint('WHATSAPP URL: $waUrl');

    try {
      final opened = await launchUrl(
        Uri.parse(waUrl),
        mode: LaunchMode.externalApplication,
      );
      debugPrint('WHATSAPP launchUrl returned: $opened');
      if (opened) {
        return TrustedContactAlertResult(
          opened: true,
          contactCount: 1,
          message:
              'WhatsApp opened for ${contact.name} ($normalized). '
              'Tap Send manually.',
        );
      }
      return TrustedContactAlertResult(
        opened: false,
        contactCount: 0,
        message: 'Could not open WhatsApp for $normalized.',
      );
    } catch (error, stackTrace) {
      debugPrint('WHATSAPP launch error: $error');
      debugPrintStack(stackTrace: stackTrace);
      return TrustedContactAlertResult(
        opened: false,
        contactCount: 0,
        message: 'WhatsApp launch failed: $error',
      );
    }
  }

  /// Opens the system share menu with the latest captured GPS location.
  Future<bool> shareCapturedLocation() async {
    final loc = currentLocation;
    if (loc == null) return false;

    final message = _buildSosMessage(location: loc);

    try {
      await SharePlus.instance.share(
        ShareParams(
          text: message,
          subject: 'Whisper Shield SOS — Emergency Location',
        ),
      );
      return true;
    } catch (error) {
      debugPrint('Location sharing failed: $error');
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // EMERGENCY ESCALATION (ONE-TAP CALL 112 ONLY)
  // ---------------------------------------------------------------------------

  static const MethodChannel _dialerChannel =
      MethodChannel('whisper_shield/dialer');

  /// One-tap dialer launch to 112 (pre-filled, does NOT auto-call).
  /// Police integration requires official ERSS/112 channel — no automatic
  /// police notification is performed here.
  Future<bool> callEmergencyServices() async {
    final uri = Uri.parse('tel:112');

    // Step 1: Try url_launcher with externalApplication (uses ACTION_VIEW on Android).
    try {
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      debugPrint('CALL 112 launchUrl(tel:112) returned: $launched');
      if (launched) return true;
    } catch (error, stackTrace) {
      debugPrint('CALL 112 launchUrl(tel:112) error: $error');
      debugPrintStack(stackTrace: stackTrace);
    }

    // Step 2: Android fallback using native Intent.ACTION_DIAL (never auto-calls).
    // Some Android 13 OEM dialers accept ACTION_DIAL even when url_launcher's
    // ACTION_VIEW + EXTRA_HEADERS returns false.
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final dialed = await _dialerChannel.invokeMethod<bool>(
          'openDialer',
          {'number': '112'},
        );
        debugPrint('CALL 112 native ACTION_DIAL returned: $dialed');
        return dialed == true;
      } catch (error, stackTrace) {
        debugPrint('CALL 112 native ACTION_DIAL error: $error');
        debugPrintStack(stackTrace: stackTrace);
      }
    }

    return false;
  }

  // ---------------------------------------------------------------------------
  // LOCAL HELPERS (GPS, RECORDING, INCIDENT STORAGE)
  // ---------------------------------------------------------------------------

  String _generateIncidentId(DateTime timestampUtc) {
    final suffix = _random
        .nextInt(0xFFFFFF)
        .toRadixString(16)
        .padLeft(6, '0');
    return 'ws_${timestampUtc.millisecondsSinceEpoch}_$suffix';
  }

  /// Requests POST_NOTIFICATIONS on Android 13+ so the foreground-service
  /// notification can be shown. Never throws and never blocks SOS if denied.
  Future<void> _requestNotificationPermission() async {
    if (!Platform.isAndroid) return;
    try {
      await FirebaseMessaging.instance.requestPermission(
        alert: true,
        badge: true,
        sound: true,
      );
    } catch (error) {
      debugPrint('Notification permission request failed: $error');
    }
  }

  /// Ensures location services are on and permission is granted.
  /// Returns null when GPS cannot be used (SOS keeps running regardless).
  Future<LocationPermission?> _ensureLocationPermission() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        debugPrint('Location services are disabled.');
        return null;
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        debugPrint('Location permission unavailable.');
        return null;
      }

      return permission;
    } catch (error) {
      debugPrint('Location permission error: $error');
      return null;
    }
  }

  Future<IncidentLocation?> _getCurrentLocation() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        debugPrint('Location services are disabled.');
        return null;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        debugPrint('Location permission unavailable.');
        final last = await Geolocator.getLastKnownPosition();
        return last == null ? null : _toIncidentLocation(last);
      }

      try {
        final position = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            timeLimit: Duration(seconds: 8),
          ),
        );
        return _toIncidentLocation(position);
      } catch (error) {
        debugPrint('Fresh GPS timed out: $error');
        final lastKnown = await Geolocator.getLastKnownPosition();
        return lastKnown == null ? null : _toIncidentLocation(lastKnown);
      }
    } catch (error) {
      debugPrint('Location error: $error');
      return null;
    }
  }

  IncidentLocation _toIncidentLocation(Position position) {
    return IncidentLocation(
      latitude: position.latitude,
      longitude: position.longitude,
      accuracy: position.accuracy,
      timestamp: DateTime.now().toUtc(),
    );
  }

  Future<String> _startEmergencyRecording(String incidentId) async {
    if (!await _audioRecorder.hasPermission()) {
      throw Exception('Microphone permission was denied.');
    }

    final dir = await getApplicationDocumentsDirectory();
    final recordingsDir = Directory('${dir.path}/whisper_shield_recordings');
    if (!await recordingsDir.exists()) {
      await recordingsDir.create(recursive: true);
    }

    final path = '${recordingsDir.path}/$incidentId.m4a';

    await _audioRecorder.start(
      const RecordConfig(
        encoder: AudioEncoder.aacLc,
        bitRate: 128000,
        sampleRate: 44100,
      ),
      path: path,
    );

    final recording = await _audioRecorder.isRecording();
    if (!recording) {
      throw Exception('Audio recorder did not start.');
    }

    debugPrint('Recording started: $path');
    return path;
  }

  Future<void> _loadLastIncident() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_currentIncidentKey);
      if (raw == null || raw.isEmpty) return;

      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final loaded = EmergencyIncident.fromJson(decoded);
        _currentIncident = loaded;
        _audioUploaded = loaded.audioUploaded;
      }
    } catch (error) {
      debugPrint('Could not load last incident: $error');
    }
  }

  Future<void> _saveIncident(EmergencyIncident incident) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode(incident.toJson());
    await prefs.setString(_currentIncidentKey, encoded);

    final history = prefs.getStringList(_incidentHistoryKey) ?? <String>[];
    final updated = <String>[encoded];
    for (final entry in history) {
      try {
        final decoded = jsonDecode(entry);
        if (decoded is Map && decoded['incidentId'] == incident.incidentId) {
          continue;
        }
      } catch (_) {}
      updated.add(entry);
      if (updated.length >= _maxStoredIncidents) break;
    }
    await prefs.setStringList(_incidentHistoryKey, updated);
  }

  @override
  void dispose() {
    _stopLiveLocationUpdates();
    _socket?.disconnect();
    _socket?.dispose();
    _audioRecorder.dispose();
    super.dispose();
  }
}
