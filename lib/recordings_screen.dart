import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

import 'services/recording_store.dart';

/// Lists every emergency recording saved on the device, newest first.
///
/// Fully offline: the `.m4a` files live in the app documents folder and are
/// played locally with `just_audio`. Uploading to the cloud is a background
/// concern handled by [EmergencyService]; this screen only shows the result.
class RecordingsScreen extends StatefulWidget {
  const RecordingsScreen({super.key});

  @override
  State<RecordingsScreen> createState() => _RecordingsScreenState();
}

class _RecordingsScreenState extends State<RecordingsScreen> {
  final RecordingStore _store = RecordingStore.instance;
  final AudioPlayer _player = AudioPlayer();

  StreamSubscription<PlayerState>? _playerStateSubscription;

  /// Latest player state. Published through a notifier (not `setState`) so that
  /// playback updates rebuild only the play/pause button, never the whole
  /// screen / list.
  final ValueNotifier<PlayerState?> _playerState =
      ValueNotifier<PlayerState?>(null);

  /// Incident currently loaded in the player (null when nothing is playing).
  String? _currentIncidentId;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _store.addListener(_onStoreChanged);
    _playerStateSubscription = _player.playerStateStream.listen((state) {
      if (!mounted) return;
      _playerState.value = state;
      if (state.processingState == ProcessingState.completed) {
        unawaited(_player.stop());
        setState(() => _currentIncidentId = null);
      }
    });
    _load();
  }

  Future<void> _load() async {
    await _store.load();
    if (!mounted) return;
    setState(() => _loading = false);
  }

  void _onStoreChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _store.removeListener(_onStoreChanged);
    _playerStateSubscription?.cancel();
    _playerState.dispose();
    _player.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // PLAYBACK
  // ---------------------------------------------------------------------------

  Future<void> _togglePlay(RecordingEntry entry) async {
    try {
      if (_currentIncidentId == entry.incidentId) {
        if (_player.playing) {
          await _player.pause();
        } else {
          await _player.play();
        }
        // The button reflects the change via _playerState; no screen rebuild.
        return;
      }

      final file = File(entry.filePath);
      if (!await file.exists()) {
        if (mounted) {
          _showMessage('Recording file is missing on this device.');
        }
        return;
      }

      await _player.stop();
      await _player.setFilePath(entry.filePath);
      if (!mounted) return;
      setState(() => _currentIncidentId = entry.incidentId);
      await _player.play();
    } catch (error) {
      debugPrint('Could not play recording: $error');
      if (mounted) {
        _showMessage('Could not play this recording.');
      }
    }
  }

  Future<void> _deleteRecording(RecordingEntry entry) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text('Delete recording?'),
          content: Text(
            'This permanently deletes the local recording for incident '
            '${_shortIncidentId(entry.incidentId)}. This cannot be undone.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );

    if (confirmed != true) return;

    if (_currentIncidentId == entry.incidentId) {
      await _player.stop();
      _currentIncidentId = null;
    }

    await _store.delete(entry.incidentId);
    if (mounted) {
      _showMessage('Recording deleted.');
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  // ---------------------------------------------------------------------------
  // FORMATTING HELPERS
  // ---------------------------------------------------------------------------

  static String _shortIncidentId(String incidentId) {
    if (incidentId.length <= 10) return incidentId;
    return incidentId.substring(incidentId.length - 10);
  }

  static String _formatDateTime(DateTime dateTime) {
    final local = dateTime.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  static String _formatDuration(int? durationMs) {
    if (durationMs == null || durationMs <= 0) return '--:--';
    final totalSeconds = (durationMs / 1000).round();
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  static String _formatSize(int bytes) {
    if (bytes <= 0) return '0 KB';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  // ---------------------------------------------------------------------------
  // BUILD
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final recordings = _store.recordings;

    return Scaffold(
      backgroundColor: const Color(0xFFF8F7FC),
      appBar: AppBar(
        elevation: 0,
        backgroundColor: Colors.transparent,
        title: const Text(
          'Recordings',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : recordings.isEmpty
              ? _emptyState()
              : ListView.separated(
                  padding: const EdgeInsets.all(16),
                  itemCount: recordings.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 12),
                  itemBuilder: (context, index) =>
                      _recordingCard(recordings[index]),
                ),
    );
  }

  Widget _emptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.mic_none_rounded,
              size: 64,
              color: Colors.grey.shade400,
            ),
            const SizedBox(height: 16),
            const Text(
              'No recordings yet',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Audio recorded during an SOS will appear here and stays on '
              'this device even without internet.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey.shade600, fontSize: 14),
            ),
          ],
        ),
      ),
    );
  }

  Widget _recordingCard(RecordingEntry entry) {
    final isActive = _currentIncidentId == entry.incidentId;

    return Container(
      key: ValueKey<String>(entry.incidentId),
      constraints: const BoxConstraints(minHeight: 96),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        children: [
          ValueListenableBuilder<PlayerState?>(
            valueListenable: _playerState,
            builder: (context, state, _) {
              final isPlaying = isActive && (state?.playing ?? _player.playing);
              return IconButton.filledTonal(
                onPressed: () => _togglePlay(entry),
                icon: Icon(
                  isPlaying
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                ),
                tooltip: isPlaying ? 'Pause' : 'Play',
              );
            },
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _formatDateTime(entry.recordedAt),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'ID: ${_shortIncidentId(entry.incidentId)}  •  '
                  '${_formatDuration(entry.durationMs)}  •  '
                  '${_formatSize(entry.sizeBytes)}',
                  style: TextStyle(
                    color: Colors.grey.shade600,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 8),
                _statusChip(entry.status),
              ],
            ),
          ),
          IconButton(
            onPressed: () => _deleteRecording(entry),
            icon: const Icon(Icons.delete_outline_rounded),
            color: Colors.red.shade400,
            tooltip: 'Delete',
          ),
        ],
      ),
    );
  }

  Widget _statusChip(RecordingUploadStatus status) {
    late final Color background;
    late final Color foreground;

    switch (status) {
      case RecordingUploadStatus.uploaded:
        background = const Color(0xFFE3F5E9);
        foreground = const Color(0xFF1B7F3B);
        break;
      case RecordingUploadStatus.failed:
        background = const Color(0xFFFDE7E7);
        foreground = const Color(0xFFB3261E);
        break;
      case RecordingUploadStatus.pending:
        background = const Color(0xFFEDE7FF);
        foreground = const Color(0xFF5B3FCF);
        break;
    }

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          status.label,
          style: TextStyle(
            color: foreground,
            fontSize: 12,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    );
  }
}
