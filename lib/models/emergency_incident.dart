/// Sources that can trigger the single central EmergencyService SOS flow.
enum EmergencyTriggerSource {
  manualButton('manual_sos', 'Manual SOS button'),
  secretPhrase('codeword', 'Secret phrase'),
  gesture('gesture', 'Gesture'),
  quickTile('quick_tile', 'Quick Settings tile');

  const EmergencyTriggerSource(this.apiValue, this.label);

  final String apiValue;
  final String label;

  static EmergencyTriggerSource fromApiValue(String? value) {
    switch (value) {
      case 'codeword':
      case 'secret_phrase':
        return EmergencyTriggerSource.secretPhrase;
      case 'gesture':
        return EmergencyTriggerSource.gesture;
      case 'quick_tile':
        return EmergencyTriggerSource.quickTile;
      case 'manual_sos':
      case 'manual_button':
      default:
        return EmergencyTriggerSource.manualButton;
    }
  }
}

/// Lifecycle state of an emergency incident saved locally.
enum IncidentStatus {
  active('ACTIVE'),
  ended('ENDED');

  const IncidentStatus(this.value);

  final String value;

  static IncidentStatus fromValue(String? value) {
    return value == 'ENDED' ? IncidentStatus.ended : IncidentStatus.active;
  }
}

/// Simple GPS snapshot stored with an incident.
class IncidentLocation {
  final double latitude;
  final double longitude;
  final double accuracy;
  final DateTime timestamp;

  const IncidentLocation({
    required this.latitude,
    required this.longitude,
    required this.accuracy,
    required this.timestamp,
  });

  Map<String, dynamic> toApiJson() => {
        'lat': latitude,
        'lng': longitude,
        'accuracy': accuracy,
      };

  Map<String, dynamic> toJson() => {
        'lat': latitude,
        'lng': longitude,
        'accuracy': accuracy,
        'timestamp': timestamp.toUtc().toIso8601String(),
      };

  factory IncidentLocation.fromJson(Map<String, dynamic> json) {
    return IncidentLocation(
      latitude: (json['lat'] as num).toDouble(),
      longitude: (json['lng'] as num).toDouble(),
      accuracy: (json['accuracy'] as num?)?.toDouble() ?? 0,
      timestamp: DateTime.tryParse(json['timestamp']?.toString() ?? '') ??
          DateTime.now().toUtc(),
    );
  }

  String get googleMapsUrl =>
      'https://www.google.com/maps/search/?api=1&query=$latitude,$longitude';
}

/// Local record of a single SOS incident.
class EmergencyIncident {
  final String incidentId;
  final int? backendAlertId;
  final EmergencyTriggerSource triggerSource;
  final DateTime startedAt;
  final DateTime? endedAt;
  final IncidentStatus status;
  final IncidentLocation? initialLocation;
  final IncidentLocation? lastLocation;
  final int locationUpdateCount;
  final String? audioPath;
  final bool audioUploaded;

  const EmergencyIncident({
    required this.incidentId,
    required this.triggerSource,
    required this.startedAt,
    required this.status,
    this.backendAlertId,
    this.endedAt,
    this.initialLocation,
    this.lastLocation,
    this.locationUpdateCount = 0,
    this.audioPath,
    this.audioUploaded = false,
  });

  IncidentLocation? get bestLocation => lastLocation ?? initialLocation;

  EmergencyIncident copyWith({
    int? backendAlertId,
    DateTime? endedAt,
    IncidentStatus? status,
    IncidentLocation? initialLocation,
    IncidentLocation? lastLocation,
    int? locationUpdateCount,
    String? audioPath,
    bool? audioUploaded,
  }) {
    return EmergencyIncident(
      incidentId: incidentId,
      backendAlertId: backendAlertId ?? this.backendAlertId,
      triggerSource: triggerSource,
      startedAt: startedAt,
      endedAt: endedAt ?? this.endedAt,
      status: status ?? this.status,
      initialLocation: initialLocation ?? this.initialLocation,
      lastLocation: lastLocation ?? this.lastLocation,
      locationUpdateCount: locationUpdateCount ?? this.locationUpdateCount,
      audioPath: audioPath ?? this.audioPath,
      audioUploaded: audioUploaded ?? this.audioUploaded,
    );
  }

  Map<String, dynamic> toJson() => {
        'incidentId': incidentId,
        'backendAlertId': backendAlertId,
        'triggerType': triggerSource.apiValue,
        'startedAt': startedAt.toUtc().toIso8601String(),
        'endedAt': endedAt?.toUtc().toIso8601String(),
        'status': status.value,
        'initialLocation': initialLocation?.toJson(),
        'lastLocation': lastLocation?.toJson(),
        'locationUpdateCount': locationUpdateCount,
        'audioPath': audioPath,
        'audioUploaded': audioUploaded,
      };

  factory EmergencyIncident.fromJson(Map<String, dynamic> json) {
    final initialJson = json['initialLocation'];
    final lastJson = json['lastLocation'];

    return EmergencyIncident(
      incidentId: json['incidentId'].toString(),
      backendAlertId: int.tryParse(json['backendAlertId']?.toString() ?? ''),
      triggerSource:
          EmergencyTriggerSource.fromApiValue(json['triggerType']?.toString()),
      startedAt: DateTime.tryParse(json['startedAt']?.toString() ?? '') ??
          DateTime.now().toUtc(),
      endedAt: DateTime.tryParse(json['endedAt']?.toString() ?? ''),
      status: IncidentStatus.fromValue(json['status']?.toString()),
      initialLocation: initialJson is Map<String, dynamic>
          ? IncidentLocation.fromJson(initialJson)
          : null,
      lastLocation: lastJson is Map<String, dynamic>
          ? IncidentLocation.fromJson(lastJson)
          : null,
      locationUpdateCount: (json['locationUpdateCount'] as num?)?.toInt() ?? 0,
      audioPath: json['audioPath']?.toString(),
      audioUploaded: json['audioUploaded'] == true,
    );
  }
}
