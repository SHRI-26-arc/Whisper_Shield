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
import 'recording_store.dart';
import 'trusted_contacts_store.dart';
import 'user_name_store.dart';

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
  final UserNameStore _userNameStore;
  final AudioRecorder _audioRecorder = AudioRecorder();
  final Random _random = Random();

  socket_io_client.Socket? _socket;

  // Foreground location stream (survives screen lock / app backgrounding while
  // SOS is ACTIVE). Replaces the old Timer.periodic loop.
  StreamSubscription<Position>? _liveLocationSubscription;
  bool _liveLocationActive = false;

  // Offline SMS fallback: retries the backend every 30s while SOS is ACTIVE.
  Timer? _offlineRetryTimer;
  bool _offlineSmsSent = false;

  // Initial SOS SMS: sent automatically the moment SOS is triggered, at most
  // ONCE per SOS session (reset at SOS start).
  bool _initialSmsSent = false;

  // Tracking-link SMS: sent at most ONCE per incident (guarded by incidentId).
  bool _trackingLinkSmsSent = false;
  String? _trackingLinkSmsIncidentId;

  // "Repeat SMS until acknowledged": a self-rescheduling reminder timer that
  // re-sends the reminder SMS to all trusted contacts until the tracking page
  // button is tapped (acknowledged). Every [AppConfig.reminderInterval] for the
  // first [AppConfig.maxFastReminders] sends, then every
  // [AppConfig.slowReminderInterval] until acknowledged / SOS ends.
  Timer? _reminderTimer;
  int _reminderCount = 0;

  // Acknowledgement state. Set the moment the trusted contact taps the
  // "I am coming" button (received over Socket.IO or the poll fallback).
  bool _sosAcknowledged = false;
  String? _acknowledgedBy;

  // Fallback acknowledgement poll (only while SOS is active and unacknowledged,
  // e.g. while Socket.IO is down / the device is offline). Started with SOS and
  // stopped the moment the acknowledgement arrives or SOS ends.
  Timer? _ackPollTimer;

  // Prevents overlapping backend-recovery attempts. Timer.periodic could
  // otherwise re-enter if a tick takes longer than the poll interval.
  bool _recoveringBackend = false;

  // Set once the service is torn down so no SMS is sent after dispose().
  bool _disposed = false;

  // Socket.IO connectivity watchdog: while the socket is disconnected this
  // polls the native network state and reconnects the moment internet returns
  // (offline -> online). It is stopped as soon as the socket connects, so it
  // never runs while online.
  Timer? _connectivityMonitorTimer;
  static const Duration _connectivityPollInterval = Duration(seconds: 5);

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
    UserNameStore? userNameStore,
  })  : _contactsStore = contactsStore ?? const TrustedContactsStore(),
        _audioUploadQueue = audioUploadQueue ?? AudioUploadQueue(),
        _userNameStore = userNameStore ?? const UserNameStore();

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

  /// True once a trusted contact tapped "I am coming" on the tracking page.
  bool get sosAcknowledged => _sosAcknowledged;

  /// Name of the contact who acknowledged (may be null — then the browser did
  /// not provide a name).
  String? get acknowledgedBy => _acknowledgedBy;

  /// Exact bilingual acknowledgement text shown in the app. Includes the
  /// contact name when known, otherwise the generic text.
  String get acknowledgementMessage {
    final by = _acknowledgedBy;
    if (by != null && by.isNotEmpty) {
      return '✓ SOS dekh liya gaya / Your SOS has been seen — $by';
    }
    return '✓ SOS dekh liya gaya / Your SOS has been seen';
  }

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
    await RecordingStore.instance.load();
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
    // Reuse the existing socket instance — never create a second one. If it is
    // already created (e.g. a previous attempt failed) just make sure we are
    // trying to connect again instead of silently giving up.
    if (_socket != null) {
      _connectSocketIfNeeded();
      return;
    }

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
            .setReconnectionDelayMax(30000)
            .setRandomizationFactor(0.5)
            .build(),
      );

      _socket!.onConnect((_) {
        debugPrint('REAL-TIME NETWORK CONNECTED (id: ${_socket?.id})');
        _socketConnected = true;
        _socketStatus = 'Real-time emergency network connected';
        // Online again — the connectivity watchdog is no longer needed.
        _stopConnectivityMonitor();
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
        _startConnectivityMonitor();
        notifyListeners();
      });

      _socket!.onError((error) {
        debugPrint('SOCKET ERROR: $error');
      });

      _socket!.onDisconnect((reason) {
        debugPrint('SOCKET DISCONNECTED: $reason');
        _socketConnected = false;
        _socketStatus = 'Real-time network disconnected';
        _startConnectivityMonitor();
        notifyListeners();
      });

      _socket!.io.on('reconnect_attempt', (attempt) {
        debugPrint('Socket reconnection attempt: $attempt');
        _socketConnected = false;
        _socketStatus = 'Reconnecting to emergency network...';
        notifyListeners();
      });

      _socket!.io.on('reconnect_failed', (_) {
        debugPrint('Socket reconnection attempts exhausted — waiting for '
            'connectivity to retry');
        _socketConnected = false;
        _socketStatus = 'Unable to connect to emergency network';
        _startConnectivityMonitor();
        notifyListeners();
      });

      _socket!.on('sos-alert', (data) {
        debugPrint('SOS broadcast received: $data');
      });

      _socket!.on('sos-location-update', (data) {
        debugPrint('Live location broadcast received: $data');
      });

      // Acknowledgement ("I am coming") from the tracking page — stops the
      // reminder SMS loop immediately. Fired by the backend the moment the
      // trusted contact taps the button.
      _socket!.on('sos-acknowledged', (data) {
        debugPrint('SOS acknowledged broadcast received: $data');
        _handleAcknowledgement(data);
      });

      _socket!.connect();
      _startConnectivityMonitor();
    } catch (error, stackTrace) {
      debugPrint('SOCKET INITIALIZATION ERROR: $error');
      debugPrintStack(stackTrace: stackTrace);
      _socketConnected = false;
      _socketStatus = 'Real-time network unavailable';
      _startConnectivityMonitor();
      notifyListeners();
    }
  }

  /// Connects the (reused) socket when it is not already connected. This never
  /// creates a second socket instance and never throws: [Socket.connect] is a
  /// no-op while connected and the underlying Manager.open() is idempotent
  /// while opening/open, so it is safe to call repeatedly (e.g. from the
  /// connectivity watchdog, SOS or app-resume triggers).
  void _connectSocketIfNeeded() {
    final socket = _socket;
    if (socket == null) {
      _initializeSocket();
      return;
    }
    if (_socketConnected || socket.connected) return;
    try {
      socket.connect();
    } catch (error) {
      debugPrint('Socket reconnect error: $error');
    }
  }

  /// Public, non-blocking trigger used by the UI (e.g. when the app returns to
  /// the foreground) to retry the socket if it is disconnected. Never affects
  /// the SOS / HTTP / SMS flows.
  void ensureSocketConnected() {
    if (_socketConnected) return;
    _connectSocketIfNeeded();
  }

  /// Starts (if not already running) a lightweight watchdog that polls the
  /// native network state while the socket is disconnected so we reconnect as
  /// soon as internet returns. Stopped automatically on successful connect.
  void _startConnectivityMonitor() {
    if (_connectivityMonitorTimer != null) return;
    _connectivityMonitorTimer = Timer.periodic(
      _connectivityPollInterval,
      (_) => unawaited(_checkConnectivityAndReconnect()),
    );
  }

  void _stopConnectivityMonitor() {
    _connectivityMonitorTimer?.cancel();
    _connectivityMonitorTimer = null;
  }

  Future<void> _checkConnectivityAndReconnect() async {
    if (_socketConnected) {
      _stopConnectivityMonitor();
      return;
    }
    final online = await _isDeviceOnline();
    if (!online) return;
    debugPrint('Connectivity restored — reconnecting Socket.IO');
    _connectSocketIfNeeded();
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
    _stopOfflineRetry();
    _stopReminderSms();
    _stopAckPolling();
    _offlineSmsSent = false;
    _initialSmsSent = false;
    _trackingLinkSmsSent = false;
    _trackingLinkSmsIncidentId = null;
    _recoveringBackend = false;
    _reminderCount = 0;
    _sosAcknowledged = false;
    _acknowledgedBy = null;

    try {
      await initialize();
      await refreshTrustedContacts();

      // Retry the real-time socket if it is down. Non-blocking and never
      // throws, so it can never delay or break the SOS flow below.
      _connectSocketIfNeeded();

      // Ask for SEND_SMS up-front so the offline SMS fallback can run without
      // the user having to respond mid-emergency. Never blocks the SOS flow.
      unawaited(_requestSmsPermission());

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
          ? 'Waiting for GPS (updates every 10s)...'
          : 'Initial GPS captured (updates every 10s)';
      await _saveIncident(incident);
      notifyListeners();

      // Start local .m4a emergency recording (kept safely on disk).
      try {
        final audioPath = await _startEmergencyRecording(incidentId);
        _isRecording = true;
        incident = incident.copyWith(audioPath: audioPath);
        _currentIncident = incident;
        await _saveIncident(incident);

        // Register the recording in the permanent local index immediately so
        // it is listed in the Recordings screen even before SOS ends.
        await RecordingStore.instance.upsert(
          RecordingEntry(
            incidentId: incidentId,
            filePath: audioPath,
            recordedAt: now,
            sizeBytes: await _fileSize(audioPath),
          ),
        );

        notifyListeners();
      } catch (error) {
        _isRecording = false;
        _audioUploadStatus = 'Microphone unavailable';
        debugPrint('Recording failed: $error');
        notifyListeners();
      }

      // Send the SOS alert to the Node backend with incidentId + location.
      // Check connectivity ONLY to choose the SMS body (tracking link vs
      // offline text) — the SMS itself is never gated on internet. The initial
      // SMS is fired in parallel with the backend call so neither blocks the
      // other, and the SMS can never break the backend/SOS flow.
      final online = await _isDeviceOnline();
      unawaited(_sendInitialSms(
        online: online,
        location: incident.initialLocation,
      ));

      // "Repeat SMS until acknowledged": start the reminder loop right after the
      // first SMS is fired so the first reminder goes out ~10s later, and start
      // the acknowledgement poll so an "I am coming" tap stops it immediately.
      _startReminderSms();
      _startAckPolling();

      final alertId = online ? await _sendAlertToBackend(incident) : null;
      if (alertId != null) {
        incident = incident.copyWith(backendAlertId: alertId);
        _currentIncident = incident;
        await _saveIncident(incident);
      } else {
        _backendStatus = 'Backend unreachable: retrying in background, '
            'SOS already sent via SMS';
        notifyListeners();
        _startOfflineRetry();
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

      _stopOfflineRetry();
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

    _stopOfflineRetry();
    _stopReminderSms();
    _stopAckPolling();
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

    // Hybrid audio: the local .m4a is kept permanently on device. We record
    // its final size/duration, then enqueue it for upload right away.
    final path = incident?.audioPath;
    if (incident != null && path != null && path.isNotEmpty) {
      await RecordingStore.instance.updateFileInfo(
        incidentId: incident.incidentId,
        sizeBytes: await _fileSize(path),
        durationMs: incident.endedAt
            ?.difference(incident.startedAt)
            .inMilliseconds,
      );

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
  // 10-SECOND LIVE LOCATION TRACKING
  // ---------------------------------------------------------------------------

  /// Starts a foreground location stream that keeps delivering GPS updates
  /// every 10 seconds while SOS is ACTIVE — even when the screen is locked or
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

      // Same saved name used in the SOS SMS (empty string when not saved).
      final savedName = await _userNameStore.load();

      final response = await http
          .post(
            Uri.parse(AppConfig.triggerEndpoint),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'incidentId': incident.incidentId,
              'triggerType': incident.triggerSource.apiValue,
              'name': savedName,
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

    // Persist the backend-assigned URL / mark failure for each recording.
    for (final uploaded in result.uploadedItems) {
      debugPrint(
        'AUDIO: uploaded, url=${uploaded.audioUrl} '
        '(incident ${uploaded.incidentId})',
      );
      await RecordingStore.instance.markUploaded(
        incidentId: uploaded.incidentId,
        audioUrl: uploaded.audioUrl,
        filename: uploaded.filename,
      );
    }
    for (final failedId in result.failedIncidentIds) {
      await RecordingStore.instance.markFailed(failedId);
    }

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
  // OFFLINE SMS FALLBACK + BACKEND RECOVERY RETRY
  // ---------------------------------------------------------------------------

  /// Exact FIRST-SMS text (sent the moment SOS triggers, online OR offline).
  ///
  /// `{link}` is the tracking page URL and the recipient taps the
  /// "I am coming" button there to acknowledge. `{name}` is the user's own name
  /// saved from the contacts screen (SharedPreferences `user_name`); when no
  /// name has been saved it falls back to the required generic "Someone".
  Future<String> _buildFirstSmsMessage() async {
    final incidentId = _currentIncident?.incidentId ?? 'N/A';
    final trackingUrl = '${AppConfig.backendUrl}/track/$incidentId';
    final savedName = await _userNameStore.load();
    final name = savedName.isEmpty ? 'Someone' : savedName;
    return 'SOS! $name is in danger! / $name khatre me hai! '
        'Live location: $trackingUrl Link kholke button dabao.';
  }

  /// Exact REMINDER-SMS text (repeat every 10s for the first 6, then every
  /// 1 min, until the trusted contact taps "I am coming" on the tracking page).
  String _buildReminderSmsMessage() {
    final incidentId = _currentIncident?.incidentId ?? 'N/A';
    final trackingUrl = '${AppConfig.backendUrl}/track/$incidentId';
    return 'SOS abhi tak nahi dekha! / SOS not seen yet! '
        'Please link kholo: $trackingUrl';
  }

  /// Sends the INITIAL SOS SMS straight from the phone the moment SOS starts,
  /// regardless of internet. The body is the EXACT required text
  /// ([_buildFirstSmsMessage]) and always carries the live tracking link so the
  /// trusted contact can tap "I am coming" to acknowledge. If SEND_SMS is
  /// denied, opens the SMS composer instead. Guarded so it runs at most ONCE
  /// per SOS session.
  Future<void> _sendInitialSms({
    required bool online,
    IncidentLocation? location,
  }) async {
    // The offline-version SMS is additionally guarded so it can never be sent
    // twice for the same SOS session.
    if (!online && _offlineSmsSent) {
      _logSms('INITIAL SMS', 'offline SMS already sent — skipping');
      return;
    }
    if (_initialSmsSent) {
      _logSms('INITIAL SMS', 'already sent for this SOS session — skipping');
      return;
    }
    if (!_sosActive || _disposed) {
      _logSms('INITIAL SMS', 'skipped (SOS inactive/disposed)');
      return;
    }
    _initialSmsSent = true;

    final recipients = validTrustedContacts;
    if (recipients.isEmpty) {
      _logSms('INITIAL SMS', 'aborted: no valid contacts');
      _backendStatus = online
          ? 'SOS: no valid contacts to SMS'
          : 'No internet: no valid contacts to SMS';
      notifyListeners();
      return;
    }

    // Set the duplicate guards up-front (race-safe) so the offline retry /
    // recovery path can never re-send a message that already went out here.
    if (online) {
      // The initial SMS already contains the tracking link — recovery must not
      // send it again for this incident.
      _trackingLinkSmsSent = true;
      _trackingLinkSmsIncidentId = _currentIncident?.incidentId;
    } else {
      _offlineSmsSent = true;
    }

    final alreadyGranted = await _hasSmsPermission();
    _logSms(
      'INITIAL SMS',
      'starting, online=$online, contacts=${recipients.length}, '
          'permission=$alreadyGranted',
    );

    final granted =
        alreadyGranted || await _requestSmsPermissionWithTimeout();
    if (!granted) {
      _logSms('INITIAL SMS',
          'permission denied — opening SMS composer fallback');
      _backendStatus = 'SMS failed: permission denied — SMS app opened';
      notifyListeners();
      // Existing sms: intent fallback (pre-filled message, user taps Send).
      await alertAllTrustedContacts();
      return;
    }

    if (!_sosActive || _disposed) {
      _logSms('INITIAL SMS', 'SOS ended before send — aborting');
      return;
    }

    final numbers = recipients.map((c) => c.smsPhone).toList();
    final body = await _buildFirstSmsMessage();
    final outcome = await _sendSmsToNumbers(numbers, body, 'INITIAL SMS');

    if (outcome.success <= 0) {
      _backendStatus = online
          ? 'SOS SMS failed for all contacts'
          : 'No internet: SMS failed for all contacts';
    } else if (outcome.success < recipients.length) {
      _backendStatus = 'SOS sent via SMS to ${outcome.success} of '
          '${recipients.length} contacts';
    } else if (online) {
      _backendStatus =
          'SOS sent via SMS to ${outcome.success} contacts (with live link)';
    } else {
      _backendStatus =
          'No internet: SOS sent via SMS to ${outcome.success} contacts';
    }
    notifyListeners();
  }

  /// Retries the backend every 30s while SOS is ACTIVE and the initial alert
  /// never reached it. Stops itself once the incident is created (so no
  /// duplicate incidents) or when SOS ends.
  void _startOfflineRetry() {
    _stopOfflineRetry();
    _offlineRetryTimer = Timer.periodic(
      AppConfig.backendRetryInterval,
      (_) => unawaited(_attemptBackendRecovery()),
    );
  }

  void _stopOfflineRetry() {
    _offlineRetryTimer?.cancel();
    _offlineRetryTimer = null;
  }

  Future<void> _attemptBackendRecovery() async {
    // Re-entrancy guard: never run two recovery cycles at once.
    if (_recoveringBackend) return;
    if (!_sosActive || _alertSentToBackend) {
      _stopOfflineRetry();
      return;
    }

    _recoveringBackend = true;
    try {
      final incident = _currentIncident;
      if (incident == null) return;

      final alertId = await _sendAlertToBackend(incident);
      if (alertId == null) return; // still offline — try again next tick

      final updated = incident.copyWith(backendAlertId: alertId);
      _currentIncident = updated;
      await _saveIncident(updated);
      _stopOfflineRetry();
      notifyListeners();

      // Internet is back — send the live tracking link to contacts via SMS.
      await _sendTrackingLinkSms();
    } finally {
      _recoveringBackend = false;
    }
  }

  /// Sends the online SOS message (Maps link + live tracking link) by SMS once
  /// connectivity is restored and the backend incident exists. Guarded so it is
  /// sent at most ONCE per incidentId.
  Future<void> _sendTrackingLinkSms() async {
    final incidentId = _currentIncident?.incidentId;

    if (_trackingLinkSmsSent && _trackingLinkSmsIncidentId == incidentId) {
      _logSms('TRACKING SMS',
          'already sent for incident $incidentId — skipping');
      return;
    }
    if (!_sosActive || _disposed) {
      _logSms('TRACKING SMS',
          'skipped (SOS inactive/disposed) for incident $incidentId');
      return;
    }

    _trackingLinkSmsSent = true;
    _trackingLinkSmsIncidentId = incidentId;

    final recipients = validTrustedContacts;
    if (recipients.isEmpty) {
      _logSms('TRACKING SMS', 'aborted: no valid contacts');
      return;
    }

    final alreadyGranted = await _hasSmsPermission();
    _logSms(
      'TRACKING SMS',
      'starting, incident=$incidentId, contacts=${recipients.length}, '
          'permission=$alreadyGranted',
    );

    final granted =
        alreadyGranted || await _requestSmsPermissionWithTimeout();
    if (!granted) {
      _logSms('TRACKING SMS', 'permission denied — cannot send');
      _backendStatus =
          'Internet restored: tracking link ready (SMS permission denied)';
      notifyListeners();
      return;
    }

    if (!_sosActive || _disposed) {
      _logSms('TRACKING SMS', 'SOS ended before send — aborting');
      return;
    }

    final numbers = recipients.map((c) => c.smsPhone).toList();
    final outcome = await _sendSmsToNumbers(
      numbers,
      _buildSosMessage(),
      'TRACKING SMS',
    );
    _backendStatus = 'Internet restored: tracking link sent via SMS to '
        '${outcome.success} contacts';
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // REPEAT SMS UNTIL ACKNOWLEDGED
  // ---------------------------------------------------------------------------

  /// Starts (or restarts) the reminder loop. The first reminder fires after
  /// [AppConfig.reminderInterval] (10s); after [AppConfig.maxFastReminders]
  /// (6) reminders — i.e. the first 60 seconds — the interval slows to
  /// [AppConfig.slowReminderInterval] (1 min). The loop stops on
  /// acknowledgement, [endSos] or [dispose].
  void _startReminderSms() {
    _stopReminderSms();
    _reminderCount = 0;
    _scheduleNextReminder();
  }

  void _stopReminderSms() {
    _reminderTimer?.cancel();
    _reminderTimer = null;
  }

  void _scheduleNextReminder() {
    _reminderTimer?.cancel();
    _reminderTimer = null;
    if (!_sosActive || _disposed || _sosAcknowledged) return;
    final interval = _reminderCount < AppConfig.maxFastReminders
        ? AppConfig.reminderInterval
        : AppConfig.slowReminderInterval;
    _reminderTimer = Timer(interval, () => unawaited(_sendReminderSms()));
  }

  /// Sends one reminder SMS to all trusted contacts, then reschedules the next
  /// one. Never sends when the SOS has ended, the service is disposed or the
  /// acknowledgement already arrived. SMS does not need internet, so reminders
  /// keep going offline exactly as required.
  Future<void> _sendReminderSms() async {
    if (!_sosActive || _disposed || _sosAcknowledged) {
      _logSms('REMINDER SMS', 'skipped (inactive/acknowledged)');
      return;
    }

    _reminderCount++;
    final recipients = validTrustedContacts;
    if (recipients.isEmpty) {
      _logSms('REMINDER SMS',
          '#$_reminderCount aborted: no valid contacts');
      _scheduleNextReminder();
      return;
    }

    final alreadyGranted = await _hasSmsPermission();
    final granted =
        alreadyGranted || await _requestSmsPermissionWithTimeout();

    // SOS may have ended or been acknowledged while awaiting permission.
    if (!_sosActive || _disposed || _sosAcknowledged || !granted) {
      _logSms('REMINDER SMS',
          '#$_reminderCount not sent (acknowledged/ended/no permission)');
      _scheduleNextReminder();
      return;
    }

    final numbers = recipients.map((c) => c.smsPhone).toList();
    final outcome = await _sendSmsToNumbers(
      numbers,
      _buildReminderSmsMessage(),
      'REMINDER SMS',
    );
    _logSms('REMINDER SMS',
        '#$_reminderCount sent to ${outcome.success} contact(s)');
    notifyListeners();
    _scheduleNextReminder();
  }

  /// Starts the fallback acknowledgement poll (only needed when Socket.IO is
  /// down / offline). Runs while SOS is active and unacknowledged.
  void _startAckPolling() {
    _stopAckPolling();
    _ackPollTimer = Timer.periodic(
      AppConfig.ackPollInterval,
      (_) => unawaited(_pollAcknowledgement()),
    );
  }

  void _stopAckPolling() {
    _ackPollTimer?.cancel();
    _ackPollTimer = null;
  }

  /// Fallback path: polls `GET /api/incidents/:incidentId/acknowledge` every
  /// [AppConfig.ackPollInterval] (10s). Failures (offline) are swallowed — the
  /// poll simply retries; the reminder SMS loop is unaffected.
  Future<void> _pollAcknowledgement() async {
    if (!_sosActive || _disposed || _sosAcknowledged) {
      _stopAckPolling();
      return;
    }
    final incidentId = _currentIncident?.incidentId;
    if (incidentId == null) return;

    try {
      final response = await http
          .get(Uri.parse(AppConfig.incidentAcknowledgeEndpoint(incidentId)))
          .timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        if (data is Map && data['acknowledged'] == true) {
          _applyAcknowledgement(data);
        }
      }
    } catch (error) {
      debugPrint('Acknowledgement poll error (will retry): $error');
    }
  }

  /// Handles an acknowledgement received over Socket.IO. Ignores events for a
  /// different incident so a stale broadcast can never stop the wrong SOS.
  void _handleAcknowledgement(dynamic data) {
    if (data is! Map) return;
    final incidentId = _currentIncident?.incidentId;
    final incoming = data['incidentId'];
    if (incoming != null &&
        incidentId != null &&
        incoming.toString() != incidentId) {
      return;
    }
    _applyAcknowledgement(data);
  }

  /// Records the acknowledgement and stops the reminder loop AT ONCE. Sets the
  /// exposed ack state so the UI can show the "Your SOS has been seen" message.
  void _applyAcknowledgement(Map data) {
    if (_sosAcknowledged) return;
    _sosAcknowledged = true;

    final by = data['acknowledgedBy'];
    _acknowledgedBy =
        (by is String && by.trim().isNotEmpty) ? by.trim() : null;

    _stopReminderSms();
    _stopAckPolling();
    _logSms(
      'ACKNOWLEDGED',
      'received (by: ${_acknowledgedBy ?? 'unknown'}) — reminders stopped',
    );
    notifyListeners();
  }

  /// Timestamped SMS log line. Every SMS step goes through here so a silent
  /// failure can never happen again.
  void _logSms(String label, String message) {
    debugPrint('$label: $message (${DateTime.now().toIso8601String()})');
  }

  /// Sends [body] to each number individually (one native call per number) and
  /// returns how many succeeded plus the numbers that failed. The native side
  /// splits the body into a single multipart SMS, so the full message is never
  /// truncated and is never sent twice. Aborts early if SOS has ended/disposed.
  Future<({int success, List<String> failed})> _sendSmsToNumbers(
    List<String> numbers,
    String body,
    String label,
  ) async {
    var success = 0;
    final failed = <String>[];

    for (final number in numbers) {
      if (!_sosActive || _disposed) {
        _logSms(label, 'SOS ended/disposed — aborting remaining recipients');
        break;
      }
      _logSms(label, 'calling native sendSms for $number');
      try {
        final result = await _smsChannel.invokeMethod<Map<dynamic, dynamic>>(
          'sendSms',
          {
            'recipients': [number],
            'body': body,
          },
        );
        final ok = (result?['success'] as num?)?.toInt() ?? 0;
        if (ok > 0) {
          success++;
        } else {
          failed.add(number);
        }
      } catch (error) {
        _logSms(label, 'native sendSms error for $number: $error');
        failed.add(number);
      }
    }

    _logSms(label, 'native result success=$success failed=$failed');
    return (success: success, failed: failed);
  }

  Future<bool> _hasSmsPermission() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final granted = await _smsChannel.invokeMethod<bool>('hasPermission');
      return granted == true;
    } catch (error) {
      debugPrint('SMS permission check failed: $error');
      return false;
    }
  }

  Future<bool> _requestSmsPermission() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final granted = await _smsChannel.invokeMethod<bool>('requestPermission');
      return granted == true;
    } catch (error) {
      debugPrint('SMS permission request failed: $error');
      return false;
    }
  }

  /// Waits for the SEND_SMS permission result with a hard 3-second timeout so a
  /// never-resolved permission dialog can no longer stall the SMS send. On
  /// timeout it re-checks the current permission state and returns that.
  Future<bool> _requestSmsPermissionWithTimeout() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    if (await _hasSmsPermission()) return true;
    try {
      final granted = await _requestSmsPermission()
          .timeout(const Duration(seconds: 3));
      _logSms('SMS PERMISSION', granted ? 'granted' : 'denied by user');
      return granted;
    } on TimeoutException {
      _logSms('SMS PERMISSION', 'request timed out after 3s');
      final granted = await _hasSmsPermission();
      _logSms('SMS PERMISSION', 'after timeout, permission=$granted');
      return granted;
    } catch (error) {
      _logSms('SMS PERMISSION', 'request error: $error');
      return false;
    }
  }

  /// Returns true when a usable internet connection exists. Any error is
  /// treated as "online" so the normal backend path still runs.
  Future<bool> _isDeviceOnline() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      final online = await _smsChannel.invokeMethod<bool>('isNetworkAvailable');
      return online ?? true;
    } catch (error) {
      debugPrint('Network availability check failed: $error');
      return true;
    }
  }

  // ---------------------------------------------------------------------------
  // EMERGENCY ESCALATION (ONE-TAP CALL 112 ONLY)
  // ---------------------------------------------------------------------------

  static const MethodChannel _dialerChannel =
      MethodChannel('whisper_shield/dialer');

  /// Native SMS channel: background SMS fallback, SEND_SMS permission and a
  /// connectivity probe. Implemented in MainActivity (Kotlin).
  static const MethodChannel _smsChannel =
      MethodChannel('whisper_shield/sms');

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

  /// Size in bytes of a local recording (0 if it cannot be read).
  Future<int> _fileSize(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        return await file.length();
      }
    } catch (error) {
      debugPrint('Could not read recording size: $error');
    }
    return 0;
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
    _disposed = true;
    _stopOfflineRetry();
    _stopReminderSms();
    _stopAckPolling();
    _stopConnectivityMonitor();
    _stopLiveLocationUpdates();
    _socket?.disconnect();
    _socket?.dispose();
    _audioRecorder.dispose();
    super.dispose();
  }
}
