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

  static const String secretPhrase = 'whisper shield';
  static const Duration liveLocationInterval = Duration(seconds: 30);

  /// Police integration requires official ERSS/112 channel.
  static const String policeIntegrationNote =
      'Police integration requires official ERSS/112 channel';
}
