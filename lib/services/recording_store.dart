import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Upload lifecycle of a saved recording.
enum RecordingUploadStatus {
  pending('pending', 'Local only'),
  uploaded('uploaded', 'Uploaded'),
  failed('failed', 'Upload failed');

  const RecordingUploadStatus(this.value, this.label);

  final String value;
  final String label;

  static RecordingUploadStatus fromValue(String? value) {
    switch (value) {
      case 'uploaded':
        return RecordingUploadStatus.uploaded;
      case 'failed':
        return RecordingUploadStatus.failed;
      default:
        return RecordingUploadStatus.pending;
    }
  }
}

/// Metadata for a single locally-stored emergency recording.
///
/// The `.m4a` file itself lives permanently in the app documents folder
/// (`whisper_shield_recordings/`). This entry is only removed when the user
/// explicitly deletes the recording from the Recordings screen.
class RecordingEntry {
  final String incidentId;
  final String filePath;
  final DateTime recordedAt;
  final int? durationMs;
  final int sizeBytes;
  final RecordingUploadStatus status;
  final String? audioUrl;
  final String? filename;

  const RecordingEntry({
    required this.incidentId,
    required this.filePath,
    required this.recordedAt,
    this.durationMs,
    this.sizeBytes = 0,
    this.status = RecordingUploadStatus.pending,
    this.audioUrl,
    this.filename,
  });

  RecordingEntry copyWith({
    String? filePath,
    DateTime? recordedAt,
    int? durationMs,
    int? sizeBytes,
    RecordingUploadStatus? status,
    String? audioUrl,
    String? filename,
  }) {
    return RecordingEntry(
      incidentId: incidentId,
      filePath: filePath ?? this.filePath,
      recordedAt: recordedAt ?? this.recordedAt,
      durationMs: durationMs ?? this.durationMs,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      status: status ?? this.status,
      audioUrl: audioUrl ?? this.audioUrl,
      filename: filename ?? this.filename,
    );
  }

  Map<String, dynamic> toJson() => {
        'incidentId': incidentId,
        'filePath': filePath,
        'recordedAt': recordedAt.toUtc().toIso8601String(),
        'durationMs': durationMs,
        'sizeBytes': sizeBytes,
        'status': status.value,
        'audioUrl': audioUrl,
        'filename': filename,
      };

  factory RecordingEntry.fromJson(Map<String, dynamic> json) {
    return RecordingEntry(
      incidentId: json['incidentId'].toString(),
      filePath: json['filePath'].toString(),
      recordedAt: DateTime.tryParse(json['recordedAt']?.toString() ?? '') ??
          DateTime.now().toUtc(),
      durationMs: (json['durationMs'] as num?)?.toInt(),
      sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
      status: RecordingUploadStatus.fromValue(json['status']?.toString()),
      audioUrl: json['audioUrl']?.toString(),
      filename: json['filename']?.toString(),
    );
  }
}

/// Local, persistent index of every emergency recording.
///
/// Step 1 keeps recordings forever on the device (never deleted after upload)
/// and remembers their metadata in a JSON file inside
/// `whisper_shield_recordings/recordings_index.json`.
class RecordingStore extends ChangeNotifier {
  static const String folderName = 'whisper_shield_recordings';
  static const String _indexFileName = 'recordings_index.json';

  static final RecordingStore instance = RecordingStore();

  final List<RecordingEntry> _entries = [];
  bool _loaded = false;
  Future<void>? _loading;

  List<RecordingEntry> get recordings {
    final list = List<RecordingEntry>.from(_entries);
    list.sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
    return list;
  }

  bool get isLoaded => _loaded;

  /// Absolute path of the folder that permanently holds the `.m4a` files.
  Future<String> recordingsDirectoryPath() async {
    final dir = await getApplicationDocumentsDirectory();
    final recordingsDir = Directory('${dir.path}/$folderName');
    if (!await recordingsDir.exists()) {
      await recordingsDir.create(recursive: true);
    }
    return recordingsDir.path;
  }

  Future<void> load() async {
    if (_loaded) return;
    if (_loading != null) return _loading!;
    _loading = _loadInternal();
    try {
      await _loading;
    } finally {
      _loading = null;
    }
  }

  Future<void> _loadInternal() async {
    try {
      final dirPath = await recordingsDirectoryPath();
      final file = File('$dirPath/$_indexFileName');

      if (await file.exists()) {
        final raw = await file.readAsString();
        if (raw.trim().isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is List) {
            _entries.clear();
            for (final item in decoded) {
              if (item is Map) {
                try {
                  _entries.add(
                    RecordingEntry.fromJson(Map<String, dynamic>.from(item)),
                  );
                } catch (error) {
                  debugPrint('RecordingStore: skipping bad entry: $error');
                }
              }
            }
          }
        }
      }
    } catch (error) {
      debugPrint('RecordingStore: failed to load index: $error');
    }

    _loaded = true;
    notifyListeners();
  }

  Future<void> _persist() async {
    try {
      final dirPath = await recordingsDirectoryPath();
      final file = File('$dirPath/$_indexFileName');
      final encoded = jsonEncode(
        _entries.map((entry) => entry.toJson()).toList(),
      );
      await file.writeAsString(encoded, flush: true);
    } catch (error) {
      debugPrint('RecordingStore: failed to persist index: $error');
    }
  }

  /// Adds a new recording or replaces an existing entry for the same incident.
  Future<void> upsert(RecordingEntry entry) async {
    final index = _entries.indexWhere(
      (item) => item.incidentId == entry.incidentId,
    );

    if (index == -1) {
      _entries.add(entry);
    } else {
      _entries[index] = entry;
    }

    await _persist();
    notifyListeners();
  }

  /// Updates file size / duration once a recording has finished.
  Future<void> updateFileInfo({
    required String incidentId,
    int? sizeBytes,
    int? durationMs,
  }) async {
    final index = _entries.indexWhere(
      (item) => item.incidentId == incidentId,
    );
    if (index == -1) return;

    _entries[index] = _entries[index].copyWith(
      sizeBytes: sizeBytes,
      durationMs: durationMs,
    );

    await _persist();
    notifyListeners();
  }

  /// Marks a recording as successfully uploaded to the backend/cloud.
  Future<void> markUploaded({
    required String incidentId,
    String? audioUrl,
    String? filename,
  }) async {
    final index = _entries.indexWhere(
      (item) => item.incidentId == incidentId,
    );
    if (index == -1) return;

    _entries[index] = _entries[index].copyWith(
      status: RecordingUploadStatus.uploaded,
      audioUrl: audioUrl,
      filename: filename,
    );

    await _persist();
    notifyListeners();
  }

  /// Marks a recording upload as failed (local file is always kept).
  Future<void> markFailed(String incidentId) async {
    final index = _entries.indexWhere(
      (item) => item.incidentId == incidentId,
    );
    if (index == -1) return;

    _entries[index] = _entries[index].copyWith(
      status: RecordingUploadStatus.failed,
    );

    await _persist();
    notifyListeners();
  }

  /// Deletes the local `.m4a` file AND its metadata entry.
  /// Only called from the Recordings screen after user confirmation.
  Future<void> delete(String incidentId) async {
    final index = _entries.indexWhere(
      (item) => item.incidentId == incidentId,
    );
    if (index == -1) return;

    final entry = _entries.removeAt(index);

    try {
      final file = File(entry.filePath);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (error) {
      debugPrint('RecordingStore: could not delete file: $error');
    }

    await _persist();
    notifyListeners();
  }
}
