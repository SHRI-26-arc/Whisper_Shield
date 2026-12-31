/// Shared configuration for Whisper Shield.
///
/// Configure the backend URL at build/run time WITHOUT editing code:
///
/// Option A — single flag:
///   flutter run --dart-define=BACKEND_URL=https://whisper-shield-backend.onrender.com
///   flutter build apk --dart-define=BACKEND_URL=https://whisper-shield-backend.onrender.com
///
/// Option B — JSON config file (copy `.env.example.json` to `.env.json`):
///   flutter run --dart-define-from-file=.env.json
///
/// Do NOT include a trailing slash on `BACKEND_URL`.
class AppConfig {
  static const String backendUrl = String.fromEnvironment(
    'BACKEND_URL',
    defaultValue: 'https://whisper-shield.onrender.com',
  );

  static const String triggerEndpoint = '$backendUrl/api/trigger';
  static const String locationUpdateEndpoint = '$backendUrl/api/location/update';
  static const String uploadEndpoint = '$backendUrl/api/upload-audio';

  /// Acknowledgement ("I am coming") endpoint for one SOS incident.
  static String incidentAcknowledgeEndpoint(String incidentId) =>
      '$backendUrl/api/incidents/$incidentId/acknowledge';

  static const String secretPhrase = 'whisper shield';

  /// Live GPS update cadence while SOS is ACTIVE (10s for smooth tracking).
  static const Duration liveLocationInterval = Duration(seconds: 10);

  /// Background retry cadence for the backend SOS alert while it is
  /// unreachable (unchanged, independent of the live-location cadence).
  static const Duration backendRetryInterval = Duration(seconds: 30);

  /// Repeat-SMS ("until acknowledged") timings.
  /// The first [maxFastReminders] reminders go every [reminderInterval]
  /// (10s x 6 = first 60 seconds), then reminders slow down to
  /// [slowReminderInterval] (1 minute) until acknowledged.
  static const Duration reminderInterval = Duration(seconds: 10);
  static const int maxFastReminders = 6;
  static const Duration slowReminderInterval = Duration(minutes: 1);

  /// Fallback acknowledgement poll interval (only used while SOS is active and
  /// the acknowledgement has not arrived over Socket.IO yet).
  static const Duration ackPollInterval = Duration(seconds: 10);

  /// Police integration requires official ERSS/112 channel.
  static const String policeIntegrationNote =
      'Police integration requires official ERSS/112 channel';
}
