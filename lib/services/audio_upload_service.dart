import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../app_config.dart';

/// Result returned by an [AudioUploadBackend] implementation.
class AudioUploadResult {
  final bool success;
  final int? statusCode;
  final String message;

  /// Filename assigned by the backend (parsed from the response body).
  final String? filename;

  /// Absolute URL the uploaded audio can be played/downloaded from.
  final String? audioUrl;

  const AudioUploadResult({
    required this.success,
    required this.message,
    this.statusCode,
    this.filename,
    this.audioUrl,
  });
}

/// Pluggable upload interface for emergency audio recordings.
///
/// Phase 1 uses [NodeAudioUploadBackend].
/// Phase 2 can add a `FirebaseStorageAudioUploadBackend` implementing this
/// same interface without rewriting [AudioUploadQueue] or `EmergencyService`.
abstract class AudioUploadBackend {
  String get name;

  Future<AudioUploadResult> upload({
    required String incidentId,
    required String filePath,
    required DateTime recordedAt,
    int? alertId,
  });
}

/// Phase 1 implementation: uploads `.m4a` recordings to the Node.js backend.
class NodeAudioUploadBackend implements AudioUploadBackend {
  final String uploadEndpoint;
  final Duration timeout;

  const NodeAudioUploadBackend({
    this.uploadEndpoint = AppConfig.uploadEndpoint,
    this.timeout = const Duration(seconds: 60),
  });

  @override
  String get name => 'Node.js backend';

  @override
  Future<AudioUploadResult> upload({
    required String incidentId,
    required String filePath,
    required DateTime recordedAt,
    int? alertId,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse(uploadEndpoint),
    );

    // `server.js` requires a non-empty `alertId`. Fall back to `incidentId`
    // so recordings captured offline can still upload once connectivity returns.
    request.fields['alertId'] = (alertId?.toString() ?? incidentId);
    request.fields['incidentId'] = incidentId;
    request.fields['timestamp'] = recordedAt.toUtc().toIso8601String();

    request.files.add(
      await http.MultipartFile.fromPath(
        'audio',
        filePath,
      ),
    );

    final streamedResponse = await request.send().timeout(timeout);
    final response = await http.Response.fromStream(streamedResponse);

    final success = response.statusCode >= 200 && response.statusCode < 300;

    String? filename;
    String? audioUrl;

    if (success) {
      // Parse the JSON body (not just the status code) so we can persist the
      // backend-assigned filename and the playable audio URL.
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map) {
          filename = decoded['filename']?.toString();
          final rawUrl = decoded['audioUrl']?.toString();
          if (rawUrl != null && rawUrl.isNotEmpty) {
            audioUrl = rawUrl.startsWith('http')
                ? rawUrl
                : '${AppConfig.backendUrl}$rawUrl';
          }
        }
      } catch (error) {
        debugPrint('Audio upload: could not parse response body: $error');
      }
    }

    return AudioUploadResult(
      success: success,
      statusCode: response.statusCode,
      message: success
          ? 'Uploaded to $name'
          : 'Upload failed (HTTP ${response.statusCode})',
      filename: filename,
      audioUrl: audioUrl,
    );
  }
}

/// Details of a queued recording that was uploaded successfully.
class UploadedAudioInfo {
  final String incidentId;
  final String filePath;
  final String? audioUrl;
  final String? filename;

  const UploadedAudioInfo({
    required this.incidentId,
    required this.filePath,
    this.audioUrl,
    this.filename,
  });
}

/// Metadata for a recorded audio file waiting to be uploaded.
class PendingAudioUpload {
  final String incidentId;
  final int? alertId;
  final String filePath;
  final DateTime recordedAt;
  final int attempts;
  final String? lastError;

  const PendingAudioUpload({
    required this.incidentId,
    required this.filePath,
    required this.recordedAt,
    this.alertId,
    this.attempts = 0,
    this.lastError,
  });

  PendingAudioUpload copyWith({
    int? alertId,
    int? attempts,
    String? lastError,
  }) {
    return PendingAudioUpload(
      incidentId: incidentId,
      alertId: alertId ?? this.alertId,
      filePath: filePath,
      recordedAt: recordedAt,
      attempts: attempts ?? this.attempts,
      lastError: lastError ?? this.lastError,
    );
  }

  Map<String, dynamic> toJson() => {
        'incidentId': incidentId,
        'alertId': alertId,
        'filePath': filePath,
        'recordedAt': recordedAt.toUtc().toIso8601String(),
        'attempts': attempts,
        'lastError': lastError,
      };

  factory PendingAudioUpload.fromJson(Map<String, dynamic> json) {
    return PendingAudioUpload(
      incidentId: json['incidentId'].toString(),
      alertId: int.tryParse(json['alertId']?.toString() ?? ''),
      filePath: json['filePath'].toString(),
      recordedAt: DateTime.tryParse(json['recordedAt']?.toString() ?? '') ??
          DateTime.now().toUtc(),
      attempts: (json['attempts'] as num?)?.toInt() ?? 0,
      lastError: json['lastError']?.toString(),
    );
  }
}

/// Persistent summary of one queue processing pass.
class QueueProcessResult {
  final int succeeded;
  final int failed;
  final int remaining;
  final List<String> uploadedIncidentIds;

  /// Full details (url/filename) of each recording uploaded this pass.
  final List<UploadedAudioInfo> uploadedItems;

  /// Incident IDs whose upload attempt failed this pass.
  final List<String> failedIncidentIds;

  final String? lastError;

  const QueueProcessResult({
    required this.succeeded,
    required this.failed,
    required this.remaining,
    required this.uploadedIncidentIds,
    this.uploadedItems = const [],
    this.failedIncidentIds = const [],
    this.lastError,
  });
}

/// Persistent hybrid audio retry queue.
///
/// Always keeps the local `.m4a` file on disk until the configured
/// [AudioUploadBackend] confirms a successful upload.
class AudioUploadQueue {
  static const String _storageKey = 'whisper_shield_pending_audio_uploads';

  final AudioUploadBackend backend;

  List<PendingAudioUpload> _items = [];
  bool _processing = false;

  AudioUploadQueue({
    AudioUploadBackend? backend,
  }) : backend = backend ?? const NodeAudioUploadBackend();

  List<PendingAudioUpload> get items => List.unmodifiable(_items);
  int get pendingCount => _items.length;
  bool get isProcessing => _processing;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList(_storageKey) ?? const <String>[];

    final loaded = <PendingAudioUpload>[];
    for (final raw in saved) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          loaded.add(PendingAudioUpload.fromJson(decoded));
        } else if (decoded is Map) {
          loaded.add(
            PendingAudioUpload.fromJson(Map<String, dynamic>.from(decoded)),
          );
        }
      } catch (_) {
        // Ignore corrupted queue entries.
      }
    }

    _items = loaded;
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      _storageKey,
      _items.map((item) => jsonEncode(item.toJson())).toList(),
    );
  }

  Future<void> enqueue({
    required String incidentId,
    required String filePath,
    required DateTime recordedAt,
    int? alertId,
  }) async {
    if (filePath.trim().isEmpty) return;

    final existingIndex = _items.indexWhere(
      (item) => item.filePath == filePath || item.incidentId == incidentId,
    );

    if (existingIndex != -1) {
      final existing = _items[existingIndex];
      _items[existingIndex] = existing.copyWith(alertId: alertId);
    } else {
      _items.add(
        PendingAudioUpload(
          incidentId: incidentId,
          alertId: alertId,
          filePath: filePath,
          recordedAt: recordedAt,
        ),
      );
    }

    await _persist();
  }

  /// Attempts to upload all queued recordings.
  /// The local `.m4a` file is ALWAYS kept on disk — uploads never delete it.
  Future<QueueProcessResult> processQueue() async {
    if (_processing) {
      return QueueProcessResult(
        succeeded: 0,
        failed: 0,
        remaining: _items.length,
        uploadedIncidentIds: const [],
      );
    }

    _processing = true;
    int succeeded = 0;
    int failed = 0;
    String? lastError;
    final uploadedIncidentIds = <String>[];
    final uploadedItems = <UploadedAudioInfo>[];
    final failedIncidentIds = <String>[];
    final remaining = <PendingAudioUpload>[];

    try {
      for (final item in List<PendingAudioUpload>.from(_items)) {
        final file = File(item.filePath);

        if (!await file.exists()) {
          debugPrint('Queued audio file no longer exists: ${item.filePath}');
          continue;
        }

        final fileSize = await file.length();
        if (fileSize == 0) {
          debugPrint('Queued audio file is empty, skipping: ${item.filePath}');
          continue;
        }

        try {
          final result = await backend.upload(
            incidentId: item.incidentId,
            filePath: item.filePath,
            recordedAt: item.recordedAt,
            alertId: item.alertId,
          );

          if (result.success) {
            succeeded++;
            uploadedIncidentIds.add(item.incidentId);
            uploadedItems.add(
              UploadedAudioInfo(
                incidentId: item.incidentId,
                filePath: item.filePath,
                audioUrl: result.audioUrl,
                filename: result.filename,
              ),
            );
            debugPrint(
              'AUDIO: uploaded, url=${result.audioUrl} '
              '(incident ${item.incidentId}, $fileSize bytes). '
              'Keeping local file on device.',
            );
          } else {
            failed++;
            lastError = result.message;
            failedIncidentIds.add(item.incidentId);
            remaining.add(
              item.copyWith(
                attempts: item.attempts + 1,
                lastError: result.message,
              ),
            );
          }
        } catch (error) {
          failed++;
          lastError = error.toString();
          failedIncidentIds.add(item.incidentId);
          debugPrint(
            'Audio upload failed for ${item.incidentId} (keeping local file '
            'in retry queue): $error',
          );
          remaining.add(
            item.copyWith(
              attempts: item.attempts + 1,
              lastError: error.toString(),
            ),
          );
        }
      }

      _items = remaining;
      await _persist();
    } finally {
      _processing = false;
    }

    return QueueProcessResult(
      succeeded: succeeded,
      failed: failed,
      remaining: _items.length,
      uploadedIncidentIds: uploadedIncidentIds,
      uploadedItems: uploadedItems,
      failedIncidentIds: failedIncidentIds,
      lastError: lastError,
    );
  }
}
